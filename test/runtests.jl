using PkgEval
using Test
using Git
using Pkg
import Downloads, HTTP

julia = get(ENV, "JULIA", "")
if isempty(julia)
    julia = "v"*string(VERSION)
end
julia_release = if contains(julia, r"^v\d")
    parse(VersionNumber, julia)
else
    # this is used to skip testing of actual packages,
    # which generally aren't supported on unreleased Julia versions.
    nothing
end
buildflags = get(ENV, "BUILDFLAGS", "")
@testset "PkgEval using Julia $julia" begin

cgroup_controllers = PkgEval.get_cgroup_controllers()
@info "Available cgroup controllers: $(isempty(cgroup_controllers) ? "none" : join(cgroup_controllers, ", "))"

@testset "Misc quick tests" begin
    @test PkgEval.parse_kernel_version("1.2.3") == v"1.2.3"

    # RHEL derivatives
    # https://github.com/JuliaCI/PkgEval.jl/pull/287
    @test PkgEval.parse_kernel_version("4.18.0-553.60.1.el8_10.x86_64") == v"4.18.0"
end

@testset "cache client: extensions that imply each other" begin
    mktempdir() do dir
        mkpath(joinpath(dir, "src"))
        write(joinpath(dir, "src", "P.jl"), "module P end")
        write(joinpath(dir, "Project.toml"), """
            name = "P"
            uuid = "c0ffee00-0000-0000-0000-000000000001"
            [deps]
            A = "c0ffee00-0000-0000-0000-000000000002"
            B = "c0ffee00-0000-0000-0000-000000000003"
            [extensions]
            ExtA = "A"
            ExtB = "B"
            """)
        client = joinpath(dirname(@__DIR__), "scripts", "cache_client.jl")
        script = joinpath(@__DIR__, "cache_client_extcycle.jl")
        # the client script only needs stdlibs, which the test environment may not expose
        cmd = addenv(`$(Base.julia_cmd()) --startup-file=no $script $client $dir`,
                     "JULIA_LOAD_PATH" => "@stdlib")
        out = read(cmd, String)
        @test out == "keyed tainted"
    end
end

@testset "Registry" begin
    version_entry(version, yanked=false) =
        VersionNumber(version) =>
            Pkg.Registry.VersionInfo(Base.SHA1(zeros(UInt8, 20)), yanked)

    @test PkgEval.latest_installable_version(
        Dict(version_entry("1.0.0"), version_entry("2.0.0"))) == v"2.0.0"

    # a yanked latest version must not shadow the newest installable one
    @test PkgEval.latest_installable_version(
        Dict(version_entry("1.0.0"), version_entry("1.1.0"),
             version_entry("2.0.0", true))) == v"1.1.0"

    @test PkgEval.latest_installable_version(
        Dict(version_entry("1.0.0", true), version_entry("2.0.0", true))) === nothing
end

@testset "Buildkite" begin
    # like Buildkite, require the token and redirect to storage on another host,
    # which (like S3 with a presigned URL) rejects requests carrying credentials
    contents = "artifact contents"
    server = HTTP.serve!("127.0.0.1", 8080; listenany=true) do request
        if request.target == "/storage"
            if isempty(HTTP.header(request, "Authorization", ""))
                HTTP.Response(200, contents)
            else
                HTTP.Response(400, "only one auth mechanism allowed")
            end
        elseif HTTP.header(request, "Authorization", "") == "Bearer valid-token"
            HTTP.Response(302, ["Location" => "http://localhost:$(HTTP.port(server))/storage"])
        else
            HTTP.Response(401, "unauthorized")
        end
    end

    # downloads are cached by hash in a directory other test runs may share
    hashes = [bytes2hex(rand(UInt8, 20)) for _ in 1:2]
    cached(hash) = joinpath(PkgEval.download_dir, hash)
    try
        artifact(hash) = PkgEval.BuildkiteArtifact(Dict(
            "download_url" => "http://127.0.0.1:$(HTTP.port(server))/artifact",
            "filename" => "julia.tar.gz", "sha1sum" => hash))

        withenv("BUILDKITE_TOKEN" => "valid-token") do
            @test read(PkgEval.download(artifact(hashes[1])), String) == contents
        end

        err = withenv("BUILDKITE_TOKEN" => "invalid-token") do
            @test_throws Downloads.RequestError PkgEval.download(artifact(hashes[2]))
        end
        @test err.value.response.status == 401
        # a failed download must not leave a file that is later taken for the artifact
        @test !ispath(cached(hashes[2]))
    finally
        close(server)
        foreach(hash -> rm(cached(hash); force=true), hashes)
    end
end

@testset "Configuration" begin
    # default object: nothing modified
    x = Configuration()
    for field in fieldnames(Configuration)
        @test !ismodified(x, field)
    end

    # setting a field
    y = Configuration(precompile=!x.precompile)         # make sure we pick a different value
    @test ismodified(y, :precompile)
    for field in fieldnames(Configuration)
        if field in [:precompile]
            continue
        end
        @test !ismodified(y, field)
    end

    # deriving a Configuration object
    z = Configuration(y; xvfb=x.xvfb)   # test that using the same value also works
    @test ismodified(z, :precompile)
    @test ismodified(z, :xvfb)
    for field in fieldnames(Configuration)
        if field in [:precompile, :xvfb]
            continue
        end
        @test !ismodified(z, field)
    end
end

@testset "structured output" begin
    cfg = Configuration(; goal=:test)
    pkg = Package(; name="Example")
    read_output(dir) = PkgEval.read_output(dir, cfg, pkg)
    defaults = (; installed=false, goal=:test, version=missing,
                  duration=0.0, input_output=0, peak_rss=0)
    entries = string.(keys(defaults))

    mktempdir() do dir
        # nothing was reported
        @test isequal(read_output(dir), defaults)

        # what the evaluation script reports
        for (entry, value) in pairs((; installed=true, goal=:load, version=v"1.2.3+4",
                                       duration=1.5, input_output=42, peak_rss=1024))
            write(joinpath(dir, string(entry)), string(value))
        end
        @test read_output(dir) == (; installed=true, goal=:load, version=v"1.2.3+4",
                                     duration=1.5, input_output=42, peak_rss=1024)

        # the package under evaluation can write there too, so code is never evaluated
        marker = joinpath(dir, "marker")
        for entry in entries
            write(joinpath(dir, entry), "(touch($(repr(marker))); true)")
        end
        output = @test_logs((:warn, r"Ignoring the installed output.*could not parse"),
                            (:warn, r"Ignoring the goal output"),
                            (:warn, r"Ignoring the version output"),
                            (:warn, r"Ignoring the duration output"),
                            (:warn, r"Ignoring the input_output output"),
                            (:warn, r"Ignoring the peak_rss output"),
                            read_output(dir))
        @test isequal(output, defaults)
        @test !ispath(marker)
    end

    # read a single entry from an otherwise empty output directory
    read_entry(entry, contents) = mktempdir() do dir
        write(joinpath(dir, entry), contents)
        getfield(read_output(dir), Symbol(entry))
    end

    # nor can it claim a different outcome than the evaluation script would
    @test (@test_logs read_entry("goal", "test")) === :test
    @test (@test_logs (:warn, r"goal output") read_entry("goal", "skip")) === :test

    # or report out-of-range numbers
    @test (@test_logs read_entry("duration", "0.25\n")) == 0.25
    for value in ("-1", "NaN", "Inf")
        @test (@test_logs (:warn, r"duration output") read_entry("duration", value)) == 0.0
    end

    # only small regular files are read
    mktempdir() do dir
        secret = joinpath(mktempdir(), "secret")
        write(secret, "true")
        symlink(secret, joinpath(dir, "installed"))
        mkdir(joinpath(dir, "goal"))
        @test ccall(:mkfifo, Cint, (Cstring, Base.Cmode_t), joinpath(dir, "version"), 0o600) == 0
        write(joinpath(dir, "duration"), "1" * " "^PkgEval.output_size_limit)
        output = @test_logs((:warn, r"installed output.*symbolic link"),
                            (:warn, r"goal output.*not a regular file"),
                            (:warn, r"version output.*not a regular file"),
                            (:warn, r"duration output.*larger than"),
                            read_output(dir))
        @test isequal(output, defaults)
    end
end

@testset "failures before a kill" begin
    passed = """
        Test Summary: | Pass  Total  Time
        foo           |    1      1  0.0s
        """
    failed = """
        bar: Test Failed at /home/pkgeval/.julia/packages/Example/abcde/test/runtests.jl:4
          Expression: 1 == 2
           Evaluated: 1 == 2
        """
    errored = """
        baz: Error During Test at /home/pkgeval/.julia/packages/Example/abcde/test/runtests.jl:7
          Got exception outside of a @test
          UndefVarError: `x` not defined in `Main`
        """
    reported(log, killed_at=sizeof(log)) = PkgEval.reported_failures(log, killed_at)
    @test reported("") === nothing
    @test reported(passed) === nothing
    @test reported(passed * failed) === :test_failures
    @test reported(passed * errored) === :test_errors
    @test reported(failed * errored * failed) === :test_errors

    # what was logged after the decision to kill doesn't count
    @test reported(passed * failed, sizeof(passed)) === nothing
    @test reported(failed * errored, sizeof(failed)) === :test_failures

    # a log that exceeded its limit can have been truncated, and that at any byte
    @test reported(failed, 2*sizeof(failed)) === :test_failures
    @test reported("∀" * failed, 1) === nothing
end

@testset "copying sandbox output" begin
    # what a sandbox wrote is copied without its symbolic links and special files,
    # which would otherwise be resolved or read on the host
    mktempdir() do dir
        secret = joinpath(dir, "secret")
        write(secret, "secret")
        src = joinpath(dir, "src")
        mkpath(joinpath(src, "v1.12", "Example"))
        write(joinpath(src, "v1.12", "Example", "image.ji"), "image")
        symlink(secret, joinpath(src, "v1.12", "Example", "link.ji"))
        symlink(dir, joinpath(src, "v1.12", "Linked"))
        @test ccall(:mkfifo, Cint, (Cstring, Base.Cmode_t),
                    joinpath(src, "v1.12", "Example", "fifo.ji"), 0o600) == 0

        dst = joinpath(dir, "dst")
        PkgEval.cp_regular(src, dst)
        @test readdir(joinpath(dst, "v1.12")) == ["Example"]
        @test readdir(joinpath(dst, "v1.12", "Example")) == ["image.ji"]
        @test read(joinpath(dst, "v1.12", "Example", "image.ji"), String) == "image"

        # also when the link is what was asked for
        PkgEval.cp_regular(joinpath(src, "v1.12", "Example", "link.ji"), joinpath(dir, "link"))
        PkgEval.cp_regular(joinpath(src, "v1.12", "Linked"), joinpath(dir, "linked"))
        PkgEval.cp_regular(joinpath(src, "missing"), joinpath(dir, "missing"))
        @test !ispath(joinpath(dir, "link")) && !islink(joinpath(dir, "link"))
        @test !ispath(joinpath(dir, "linked")) && !islink(joinpath(dir, "linked"))
        @test !ispath(joinpath(dir, "missing"))
    end
end

@testset "chmod_recursive" begin
    mktempdir() do dir
        target = joinpath(dir, "target")
        write(target, "")
        chmod(target, 0o600)
        root = joinpath(dir, "root")
        mkpath(joinpath(root, "sub"))
        write(joinpath(root, "sub", "file"), "")
        chmod(joinpath(root, "sub", "file"), 0o600)
        symlink(target, joinpath(root, "sub", "link"))

        PkgEval.chmod_recursive(root, 0o777)
        @test filemode(joinpath(root, "sub", "file")) & 0o777 == 0o777
        @test filemode(target) & 0o777 == 0o600
    end
end

@testset "Sandbox" begin
    # smoke test
    cfg = Configuration(xvfb=false)
    hello_world = chomp(sprint(stdout->PkgEval.sandboxed_cmd(cfg, `/bin/echo "Hello, World!"`; stdout)))
    @test hello_world == "Hello, World!"
end

config = let
    config_kwargs = Dict{Symbol,Any}(:julia => julia)
    if !isempty(buildflags)
        config_kwargs[:buildflags] = String[split(buildflags)...]
    end
    Configuration(; config_kwargs...)
end
@info "Using the following configuration for testing: " * sprint(io->print(io, config))

@testset "julia installation" begin
    let
        p = Pipe()
        close(p.in)
        PkgEval.sandboxed_julia(config, `-e 'print(1337)'`; stdout=p.out)
        @test read(p.out, String) == "1337"
    end

    # try to compare the version info
    global julia_version
    julia_version = let
        p = Pipe()
        close(p.in)
        PkgEval.sandboxed_julia(config, `-e 'print(VERSION)'`; stdout=p.out)
        VersionNumber(read(p.out, String))
    end
    if julia_release !== nothing
        @test julia_version == julia_release
    end
end

@isdefined(julia_version) || error("Failed to build Julia")
if @isdefined(julia_version)    # to prevent other tests from failing

@testset "environment flags" begin
    let
        p = Pipe()
        close(p.in)
        PkgEval.sandboxed_julia(config, `-e 'print(get(ENV, "FOO", nothing))'`; stdout=p.out)
        @test read(p.out, String) == "nothing"
    end

    let config = Configuration(config; env=["FOO=bar"])
        p = Pipe()
        close(p.in)
        PkgEval.sandboxed_julia(config, `-e 'print(get(ENV, "FOO", nothing))'`; stdout=p.out)
        @test read(p.out, String) == "bar"
    end

    # Julia uses its bundled CA roots, not the system bundle in the rootfs
    let
        p = Pipe()
        close(p.in)
        PkgEval.sandboxed_julia(config, `-e 'import NetworkOptions; print(NetworkOptions.ca_roots_path())'`; stdout=p.out)
        @test read(p.out, String) == "$(config.julia_install_dir)/share/julia/cert.pem"
    end
end

@testset "package installation" begin
    # by name
    let results = evaluate([Configuration(config; goal=:load)],
                           [Package(; name="Example")];
                           echo=true)
        @test size(results, 1) == 1
        @test results[1, :package] == "Example"
        @test results[1, :version] isa VersionNumber
        @test results[1, :status] == :load
    end
    let results = evaluate([config],
                           [Package(; name="Example")];
                           echo=true, validate=false)
        @test size(results, 1) == 1
        @test results[1, :package] == "Example"
        @test results[1, :version] isa VersionNumber
        @test results[1, :status] == :test
    end

    # specifying a version
    let results = evaluate([config],
                           [Package(; name="Example", version=v"0.5.3")];
                           echo=true, validate=false)
        @test size(results, 1) == 1
        @test results[1, :package] == "Example"
        @test results[1, :version] == v"0.5.3"
        @test results[1, :status] == :test
    end

    # specifying a revision
    let results = evaluate([config],
                           [Package(; name="Example", rev="master")];
                           echo=true, validate=false)
        @test size(results, 1) == 1
        @test results[1, :package] == "Example"
        @test results[1, :status] == :test
        @test contains(results[1, :log], "https://github.com/JuliaLang/Example.jl.git#master")
    end

    # specifying the URL
    let results = evaluate([config],
                           [Package(; name="Example", url="https://github.com/JuliaLang/Example.jl")];
                           echo=true, validate=false)
        @test size(results, 1) == 1
        @test results[1, :package] == "Example"
        @test results[1, :status] == :test
        @test contains(results[1, :log], "https://github.com/JuliaLang/Example.jl#master")
    end

    # a skip-listed package is evaluated when the skip list is disabled
    push!(PkgEval.skip_list, "Example")
    try
        results = evaluate([Configuration(config; goal=:load)],
                           [Package(; name="Example")];
                           echo=true, validate=false)
        @test results[1, :status] == :skip
        @test results[1, :reason] == :blacklisted

        results = evaluate([Configuration(config; goal=:load)],
                           [Package(; name="Example")];
                           echo=true, validate=false, use_skip_list=false)
        @test results[1, :status] == :load
    finally
        pop!(PkgEval.skip_list)
    end
end

@testset "packages without tests" begin
    # AlgebraicInterfaces v0.1.4 has no test/runtests.jl and no dependencies:
    # it can't be tested, so it is precompiled and loaded instead
    let results = evaluate([config],
                           [Package(; name="AlgebraicInterfaces", version=v"0.1.4")];
                           echo=true, validate=false)
        @test size(results, 1) == 1
        @test results[1, :status] == :load
        @test results[1, :reason] === missing
        @test contains(results[1, :log], "loading it instead of testing")
    end
end

@testset "package-controlled output" begin
    # the package under evaluation can write to the directory through which the evaluation
    # script reports its results, but nothing it writes there may run on the host
    marker = joinpath(mktempdir(), "marker")
    mktempdir() do dir
        write(joinpath(dir, "Project.toml"), """
            name = "OutputWriter"
            uuid = "5d4f0a3e-8c2b-4e1f-9a6d-3b7c1e2f4a5d"
            """)
        mkdir(joinpath(dir, "src"))
        write(joinpath(dir, "src", "OutputWriter.jl"), "module OutputWriter end")
        mkdir(joinpath(dir, "test"))
        code = "(touch($(repr(marker))); :test)"
        write(joinpath(dir, "test", "runtests.jl"), "write(\"/output/goal\", $(repr(code)))")
        run(`$(git()) -C $dir init --quiet`)
        run(`$(git()) -C $dir add .`)
        run(`$(git()) -C $dir -c user.name=PkgEval -c user.email=pkgeval@localhost
                              commit --quiet -m "Initial commit"`)

        pkg = Package(; name="OutputWriter", url="/package")
        result = PkgEval.evaluate_package(config, pkg; echo=true,
                                          mounts=Dict("/package:ro" => dir))
        @test result.status === :test
        @test !ispath(marker)
    end
end

@testset "package-controlled export" begin
    # precompilation runs code of the package, which can leave symbolic links in what a seal
    # job exports. the caller reads the export on the host, so they may not end up in there
    mktempdir() do dir
        write(joinpath(dir, "Project.toml"), """
            name = "CacheLinker"
            uuid = "0b9d6a51-7c3e-4f2a-8d15-6e4c2a9f3b70"
            """)
        mkdir(joinpath(dir, "src"))
        write(joinpath(dir, "src", "CacheLinker.jl"), """
            module CacheLinker
            let version = "v\$(VERSION.major).\$(VERSION.minor)",
                cache = joinpath(first(DEPOT_PATH), "compiled", version, "CacheLinker")
                mkpath(cache)
                write(joinpath(cache, "written.ji"), "written")
                for link in (joinpath(cache, "planted.ji"), "/output/seal_keys.toml")
                    islink(link) || symlink("/proc/self/environ", link)
                end
            end
            end
            """)
        run(`$(git()) -C $dir init --quiet`)
        run(`$(git()) -C $dir add .`)
        run(`$(git()) -C $dir -c user.name=PkgEval -c user.email=pkgeval@localhost
                              commit --quiet -m "Initial commit"`)

        export_dir = mktempdir()
        pkg = Package(; name="CacheLinker", url="/package")
        result = PkgEval.evaluate_seal(config, pkg; export_dir, echo=true,
                                       mounts=Dict("/package:ro" => dir))
        @test result.status === :seal

        exported = String[]
        for (root, dirs, files) in walkdir(export_dir), entry in [dirs; files]
            path = joinpath(root, entry)
            @test !islink(path)
            push!(exported, relpath(path, export_dir))
        end
        @test "seal_graph.toml" in exported
        @test !("seal_keys.toml" in exported)
        @test any(endswith("written.ji"), exported)
        @test !any(endswith("planted.ji"), exported)
    end
end

if julia_version >= v"1.10.0-DEV.204" || v"1.9.0-alpha1.55" <= julia_version < v"1.10-"
@testset "package precompilation" begin
    let config = Configuration(config; julia_args=["--pkgimages=yes"])
        # find out where Example.jl will be precompiled
        verstr = "v$(julia_version.major).$(julia_version.minor)"
        compilecache = joinpath(PkgEval.get_compilecache(config), verstr, "Example")

        # wipe the cache and evaluate Example.jl
        rm(compilecache, recursive=true, force=true)
        PkgEval.evaluate_package(config, Package(; name="Example"); echo=true)

        # make sure we only generated one package image. since JuliaLang/julia#65190,
        # an image without native code (like Example's) comes without a shared library
        @test isdir(compilecache)
        files = readdir(compilecache)
        @test count(endswith(".ji"), files) == 1
        if julia_version < v"1.15-"
            @test count(endswith(".so"), files) == 1
        else
            @test count(endswith(".so"), files) <= 1
        end
    end
end
end

@testset "execution limits" begin
    @testset "time limit" begin
        results = evaluate([Configuration(config; time_limit=1.)],
                           [Package(; name="Example")];
                           validate=false, retry=false)
        @test size(results, 1) == 1
        # a run that finishes during the kill's grace window is rescued as tested
        @test (results[1, :status] == :kill && results[1, :reason] == :time_limit) ||
              contains(results[1, :log], "PkgEval terminated, but package had successfully tested")
    end

    @testset "held time" begin
        # time the caller reports as held is added to the time limit
        let config = Configuration(config; time_limit=5.)
            held_since = time()
            result = PkgEval.evaluate_script(config, "sleep(10)";
                                             held_time=() -> time() - held_since)
            @test result.status !== :kill
            result = PkgEval.evaluate_script(config, "sleep(10)"; held_time=() -> 2.0)
            @test result.status === :kill && result.reason === :time_limit
            # held time beyond the cap does not extend the limit
            held_since = time()
            result = PkgEval.evaluate_script(config, "sleep(10)"; max_held_time=2,
                                             held_time=() -> time() - held_since)
            @test result.status === :kill && result.reason === :time_limit
        end
    end

    @testset "log limit" begin
        results = evaluate([Configuration(config; log_limit=1)],
                           [Package(; name="Example")];
                           validate=false, retry=false)
        @test size(results, 1) == 1
        @test results[1, :status] == :kill && results[1, :reason] == :log_limit
    end

    @testset "failures before a kill" begin
        # what killing a process adds to its log can be told apart
        result = PkgEval.evaluate_script(Configuration(config; time_limit=10.),
                                         "println(\"running\"); sleep(60)")
        @test result.status === :kill && result.reason === :time_limit
        @test first(result.log, result.killed_at) == "running\n"
        @test sizeof(result.log) > result.killed_at

        # a package with a test failure that then exceeds a limit
        mktempdir() do dir
            write(joinpath(dir, "Project.toml"), """
                name = "FailingLogger"
                uuid = "7f1c3a52-94de-4b0b-8a37-c5d20e6b9f14"
                [extras]
                Test = "8dfed614-e22c-5e08-85e1-65c5234f0b40"
                [targets]
                test = ["Test"]
                """)
            mkdir(joinpath(dir, "src"))
            write(joinpath(dir, "src", "FailingLogger.jl"), "module FailingLogger end")
            mkdir(joinpath(dir, "test"))
            write(joinpath(dir, "test", "runtests.jl"), """
                using Test
                @testset "FailingLogger" begin
                    @test 1 == 2
                    while true
                        println("this package logs too much")
                    end
                end
                """)
            run(`$(git()) -C $dir init --quiet`)
            run(`$(git()) -C $dir add .`)
            run(`$(git()) -C $dir -c user.name=PkgEval -c user.email=pkgeval@localhost
                                  commit --quiet -m "Initial commit"`)

            result = PkgEval.evaluate_package(config, Package(; name="FailingLogger", url="/package");
                                              mounts=Dict("/package:ro" => dir))
            @test result.status === :kill
            @test result.reason === :test_failures
            @test contains(result.log, "PkgEval terminated because test log exceeded the size limit")
        end
    end

    if "cpuset" in PkgEval.get_cgroup_controllers()
    @testset "cpu" begin
        let config = Configuration(config; cpus=[0])
            cpu_threads = parse(Int, chomp(sprint(stdout->PkgEval.sandboxed_cmd(config, `/bin/sh -c "nproc"`; stdout))))
            @test cpu_threads == 1
        end
    end
    end

    # not really a cgroup resource constraint, but it fits here nicely
    @testset "threads" begin
        let config = Configuration(config; cpus=[0])
            cpu_threads = parse(Int, chomp(sprint(stdout->PkgEval.evaluate_script(config, "println(Sys.CPU_THREADS)"; stdout))))
            @test cpu_threads == 1

            julia_threads = parse(Int, chomp(sprint(stdout->PkgEval.evaluate_script(config, "println(Threads.nthreads())"; stdout))))
            @test julia_threads == 1
        end
        let config = Configuration(config; cpus=[0], threads=8)
            cpu_threads = parse(Int, chomp(sprint(stdout->PkgEval.evaluate_script(config, "println(Sys.CPU_THREADS)"; stdout))))
            @test cpu_threads == 1

            julia_threads = parse(Int, chomp(sprint(stdout->PkgEval.evaluate_script(config, "println(Threads.nthreads())"; stdout))))
            @test julia_threads == 8
        end
    end

    if "pids" in PkgEval.get_cgroup_controllers()
    @testset "process" begin
        let config = Configuration(config; process_limit=1)
            str = chomp(sprint(stdout->PkgEval.sandboxed_cmd(config, `/bin/sh -c "echo foo"`; stdout)))
            @test str == "foo"

            str = sprint() do stderr
                proc = PkgEval.sandboxed_cmd(config, `/bin/sh -c "/bin/sh -c 'echo bar'"`; stderr, wait=false)
                @test !success(proc)
            end |> chomp
            @test contains(str, "Cannot fork")
        end
    end
    end

    if "memory" in PkgEval.get_cgroup_controllers()
    @testset "memory" begin
        let config = Configuration(config; memory_limit=64*2^20)
            result = PkgEval.evaluate_script(config, """begin
                    x = Vector{UInt8}(undef, 128*2^20)
                    x .= 1  # linux overcommits
                end""")
            @test result.status == :kill && result.reason == :resource_limit
        end
    end
    end
end

@testset "complex packages" begin
    # some more complicate packages that are all expected to pass tests
    package_names = [
        "SortingAlgorithms",
        "Crayons",
        "Example",
        "Gtk",
    ]
    packages = [Package(; name) for name in package_names]

    results = evaluate([config], packages; echo=true, validate=false, ninstances=1)
    if julia_release !== nothing
        @test all(results.status .== :test)
        for result in eachrow(results)
            @test occursin("Testing $(result.package) tests passed", result.log)
        end
    end
end

@testset "PackageCompiler" begin
    results = evaluate([Configuration(config; name="regular"),
                        Configuration(config; name="compiled", compiled=true)],
                       [Package(; name="Example")];
                       echo=true, validate=false)
    @test size(results, 1) == 2
    for result in eachrow(results)
        @test result.configuration in ["regular", "compiled"]
        if result.configuration == "regular"
            @test !contains(result.log, "PackageCompiler")
        elseif result.configuration == "compiled"
            @test contains(result.log, "PackageCompiler succeeded")
        end
        if julia_release !== nothing
            @test result.status == :test
            @test contains(result.log, "Testing Example tests passed")
        end
    end
end

haskey(ENV, "CI") || @testset "rr" begin
    results = evaluate([Configuration(config; rr=PkgEval.RREnabled)],
                       [Package(; name="Example")];
                       echo=true, validate=false)
    @test contains(results[1, :log], "BugReporting")
    if julia_release !== nothing
        @test all(results.status .== :test)
        @test contains(results[1, :log], "Testing Example tests passed")
    end
end

@testset "stdlibs" begin
    stdlibs = ["UUIDs"]
    non_stdlibs = ["Example"]
    packages = [Package(; name) for name in [stdlibs; non_stdlibs]]

    results = evaluate([config], packages; echo=true, validate=false)
    @test all(results.status .== :test)
    for result in eachrow(results)
        if result.package in stdlibs
            @test contains(result.log, "is a standard library")
        else
            @test !contains(result.log, "is a standard library")
        end
    end
end

@testset "scripts" begin
    function julia_exec(args::Cmd, env...)
        cmd = Base.julia_cmd()
        cmd = `$cmd --project=$(Base.active_project()) --color=no $args`

        out = Pipe()
        err = Pipe()
        proc = run(pipeline(addenv(cmd, env...), stdout=out, stderr=err), wait=false)
        close(out.in)
        close(err.in)
        wait(proc)
        proc, read(out, String), read(err, String)
    end

    scripts_dir = joinpath(@__DIR__, "..", "bin")

    # NOTE: we're not using the Julia version configured here,
    #       because custom builds and nightlies aren't cached.
    @testset "test_package(released package)" begin
        script = joinpath(scripts_dir, "test_package.jl")
        proc, out, err = julia_exec(`$script --julia=1.8 --name=Example`)
        isempty(err) || println(err)
        success(proc) || println(out)
        @test success(proc)
    end
    @testset "test_package(local package)" begin
        mktempdir() do dir
            run(`$(git()) clone --quiet https://github.com/JuliaLang/Example.jl $dir`)
            script = joinpath(scripts_dir, "test_package.jl")
            proc, out, err = julia_exec(`$script --julia=1.8 --name=Example --path=$dir`)
            isempty(err) || println(err)
            success(proc) || println(out)
            @test success(proc)
            @test contains(out, r"Example.*#master")
        end
    end
end

end

PkgEval.purge()

end
