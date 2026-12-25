export evaluate, evaluate_job

using Dates
using Random
using DataFrames: DataFrame, nrow, combine, groupby
using ProgressMeter: Progress, update!, next!, finish!, durationstring
using Base.Threads: @threads
import REPL

struct Job
    config::Configuration
    package::Package

    use_cache::Bool
end

# NOTE: within each status group, reasons are sorted in order of reporting priority
const reasons = [
    missing                 => missing,
    # crash
    :abort                  => "the process was aborted",
    :codegen                => "invalid LLVM IR was generated",
    :internal               => "an internal error was encountered",
    :unreachable            => "an unreachable instruction was executed",
    :gc_corruption          => "GC corruption was detected",
    :segfault               => "a segmentation fault happened",
    :inference_overflow     => "inference exceeded maximum recursion depth",
    # fail (kills can have test failures and errors as their reason too)
    :syntax                 => "package has syntax issues",
    :uncompilable           => "compilation of the package failed",
    :precompile             => "package fails to precompile",
    :method_overwriting     => "illegal method overwrites during precompilation",
    :test_failures          => "package has test failures",
    :test_errors            => "package tests unexpectedly errored",
    :binary_dependency      => "package requires a missing binary dependency",
    :missing_dependency     => "package is missing a package dependency",
    :missing_package        => "package is using an unknown package",
    :network                => "networking-related issues were detected",
    :unknown                => "there were unidentified errors",
    # kill
    :inactivity             => "tests became inactive",
    :time_limit             => "test duration exceeded the time limit",
    :log_limit              => "test log exceeded the size limit",
    :resource_limit         => "test process exceeded a resource limit",
    # skip
    :untestable             => "package does not have any tests",
    :uninstallable          => "package could not be installed",
    :unsupported            => "package is not supported by this Julia version",
    :blacklisted            => "package was blacklisted",
]

function reason_message(reason)
    i = findfirst(x -> x[1] === reason, reasons)
    if i === nothing
        return "unknown reason"
    else
        return reasons[i][2]
    end
end

function reason_severity(reason)
    i = findfirst(x -> x[1] === reason, reasons)
    return something(i, typemax(Int))
end

const compiled_lock = ReentrantLock()
const compiled_cache = Dict()
function get_compilecache(config::Configuration)
    lock(compiled_lock) do
        key = (config.julia, config.buildflags,
               config.rootfs, config.uid, config.user, config.gid, config.group, config.home)
        dir = get(compiled_cache, key, nothing)
        if dir === nothing || !isdir(dir)
            compiled_cache[key] = mktempdir(prefix="pkgeval_$(config.name)_compilecache_")
        end
        return compiled_cache[key]
    end
end

# The shared compilecaches grow without bound (every evaluation rsyncs its
# newly-compiled files back in), eventually filling the temporary filesystem
# and failing evaluations during setup (ENOSPC from `mktempdir`). When the
# available space drops below a floor, empty them. Only their contents: the
# directories may be bind-mounted into active sandboxes and are rsynced into
# by path when evaluations finish, so they must stay in place.
# This is opt-in, because the caches are also the lower layer of running sandboxes.
tempdisk_floor() =
    something(tryparse(Int, get(ENV, "PKGEVAL_TEMPDISK_FLOOR_GB", "")), 0) * Int64(2)^30
function ensure_tempdisk_space()
    min_available = tempdisk_floor()
    min_available > 0 || return
    available = try
        Base.diskstat(tempdir()).available
    catch
        return  # no disk statistics on this platform; fail open
    end
    available >= min_available && return
    # storage_lock keeps a finishing evaluation's rsync from racing the purge
    lock(storage_lock) do
        lock(compiled_lock) do
            for dir in values(compiled_cache)
                chmod_recursive(dir, 0o777) # JuliaLang/julia#47650
                for entry in readdir(dir; join=true)
                    rm(entry; recursive=true, force=true)
                end
            end
        end
    end
    @warn "Temporary disk space is low; emptied the shared compilecaches" available
    return
end

function call_held_time(held_time)
    try
        Float64(held_time())
    catch err
        @error "held time callback failed" exception=(err, catch_backtrace())
        nothing
    end
end

"""
    evaluate_script(config::Configuration, script::String, args=``)

Run a Julia script `script` in non-interactive mode, returning the process status and a
failure reason if any (both represented by a symbol), and the full log. If the script
exceeded a limit and had to be killed, `killed_at` is the size of the log at that point.

`held_time`, if given, is a function returning how many seconds the caller's infrastructure
has kept the evaluation waiting so far (e.g. cache fetches held by a proxy). Up to
`max_held_time` seconds of what it reports during this call are added to the time limit,
and the inactivity check ignores intervals in which it grew.

Refer to `sandboxed_julia`[@ref] for more possible `keyword arguments.
"""
function evaluate_script(config::Configuration, script::String, args=``;
                         env::Dict{String,String}=Dict{String,String}(),
                         mounts::Dict{String,String}=Dict{String,String}(),
                         echo::Bool=false, held_time=nothing,
                         max_held_time::Real=Inf, kwargs...)
    @assert config.log_limit > 0

    env = merge(env, Dict(
        # package hacks
        "PYTHON" => "",
        "R_HOME" => "*"
    ))
    if haskey(ENV, "JULIA_PKG_SERVER")
        env["JULIA_PKG_SERVER"] = ENV["JULIA_PKG_SERVER"]
    end

    input = Pipe()
    output = Pipe()
    if !isempty(script)
        `-e 'include_string(Main, read(stdin,String))' $args`
    end
    proc = sandboxed_julia(config, args; stdout=output, stderr=output, stdin=input,
                           wait=false, env, mounts, kwargs...)
    close(output.in)

    if !isempty(script)
        # pass the script over standard input to avoid exceeding max command line size,
        # and keep the process listing somewhat clean
        println(input, script)
    end
    close(input)

    function stop()
        if process_running(proc)
            # we need to be careful we don't end up killing only the sandbox process
            recursive_kill(proc, Base.SIGTERM)
            t = Timer(10) do timer
                recursive_kill(proc, Base.SIGKILL)
            end
            wait(proc)
            close(t)
        end
        close(output)
    end

    status = nothing
    reason = missing
    io = IOBuffer()
    # what is logged after we decided to kill the process can be our doing, e.g., the profile
    # we request also ends up in output that tests check. another limit can be exceeded before
    # the process has exited, so keep the first value
    killed_at = nothing
    started = time()
    # a failing callback must not stop the time limit from being enforced
    held_total() = held_time === nothing ? 0.0 : something(call_held_time(held_time), 0.0)
    # only what is held during this evaluation counts, e.g. not an earlier one of the
    # same package
    held_before = held_total()
    held() = held_total() - held_before
    finished = Ref(false)

    # kill on timeout; time spent held is not the package's, so the deadline
    # moves out by however much has been held by the time it is reached
    timeout_monitor = Ref{Timer}()
    function on_timeout(timer)
        process_running(proc) || return
        remaining = started + config.time_limit[] + min(held(), max_held_time) - time()
        if remaining >= 1
            # no yield between the check and the store, so the cleanup below
            # either sees this timer or stops it from being created
            finished[] || (timeout_monitor[] = Timer(on_timeout, remaining))
            return
        end
        status = :kill
        reason = :time_limit
        killed_at = something(killed_at, io.size)

        # first, send SIGUSR1 to all Julia processes to trigger a profile dump
        for pid in reverse(process_tree(proc))
            name = pid_comm(pid)
            if name !== nothing && startswith(name, "julia")
                pid_kill(pid, #=SIGUSR1=# 10)
                sleep(10)
            end
        end

        # then kill the process
        stop()
    end
    timeout_monitor[] = Timer(on_timeout, config.time_limit[])

    # kill on inactivity. Evaluations connected to the compile-cache protocol
    # legitimately idle for minutes at a time (blocked in fetches the proxy
    # holds while a dependency's derivation completes), so their windows are
    # wide — the time limit (plus any held time it allows) remains the hard bound.
    inactivity_interval = (config.goal in (:seal, :derive) ||
                           !isempty(get(env, "PKGEVAL_CACHE_SERVER", ""))) ? 1200 : 300
    previous_cpu_time = missing
    previous_io_bytes = missing
    previous_held = held()
    inactivity_monitor = Timer(inactivity_interval; interval=inactivity_interval) do timer
        process_running(proc) || return
        pid = getpid(proc)
        current_held = held()
        was_held = current_held > previous_held
        previous_held = current_held

        # check CPU usage: less than 1 second of CPU time is considered inactive
        cpu_inactive = missing
        current_cpu_time = cpu_time(pid)
        if current_cpu_time !== missing && previous_cpu_time !== missing
            cpu_inactive = 0 <= current_cpu_time - previous_cpu_time < 1
        end
        previous_cpu_time = current_cpu_time

        # check I/O usage: less than 1 MB of I/O is considered inactive
        io_inactive = missing
        current_io_bytes = io_bytes(pid)
        if current_io_bytes !== missing && previous_io_bytes !== missing
            io_inactive = 0 <= current_io_bytes - previous_io_bytes < 1_000_000
        end
        previous_io_bytes = current_io_bytes

        inactive = if io_inactive === missing
            # I/O accounting may be unavailable
            cpu_inactive === true
        else
            cpu_inactive === true && io_inactive === true
        end
        if inactive && !was_held
            status = :kill
            reason = :inactivity
            killed_at = something(killed_at, io.size)

            # first, send SIGUSR1 to trigger a profile dump
            kill(proc, #=SIGUSR1=# 10)
            sleep(10)

            # then kill the process
            stop()
        end
    end

    # collect output
    log_monitor = @async begin
        while !eof(output)
            line = readline(output; keep=true)
            echo && print(stdout, line)
            print(io, line)

            # kill on too-large logs
            if io.size > config.log_limit
                process_running(proc) || break
                status = :kill
                reason = :log_limit
                killed_at = something(killed_at, io.size)
                stop()
                break
            end
        end
        return String(take!(io))
    end

    try
        wait(proc)
    catch err
        stop()
        isa(err, InterruptException) || rethrow()
        # this is a Julia-level interrupt, probably because of a CTRL-C.
        status = :kill
    finally
        # make sure we don't leave any stray timers running
        finished[] = true
        close(timeout_monitor[])
        close(inactivity_monitor)
    end
    log = fetch(log_monitor)

    # if we didn't kill the process, figure out the status from the exit code
    if status === nothing
        if success(proc)
            status = config.goal
        elseif proc.exitcode == 134 # SIGABRT
            status = :crash
            reason = :abort
        elseif proc.exitcode == 139 # SIGSEGV
            status = :crash
            reason = :segfault
        elseif proc.exitcode == 137
            # SIGKILLs typically indicate a cgroup resource exhaustion
            status = :kill
            reason = :resource_limit
        else
            status = :fail
        end
    end

    if sizeof(log) > config.log_limit
        # even though the monitor above should have limited the log size,
        # a single line may still have exceeded the limit, so make sure we truncate.
        ind = prevind(log, config.log_limit)
        log = log[1:ind]
    end

    return (; log, status, reason, killed_at)
end

"""
    reported_failures(log, killed_at)

Whether tests had failed by the time they were killed, i.e., in the first `killed_at` bytes
of the `log`: `:test_errors`, `:test_failures`, or `nothing`. The final messages that we
otherwise recognize failures by are missing then, but Test prints each one as it happens.
"""
function reported_failures(log::String, killed_at::Int)
    log = SubString(log, 1, thisind(log, min(killed_at, sizeof(log))))
    if occursin("Error During Test at ", log)
        return :test_errors
    elseif occursin("Test Failed at ", log)
        return :test_failures
    else
        return nothing
    end
end

# The scripts in the sandbox report their results by writing one file per entry to the
# /output directory (see `write_output` in scripts/common.jl). The package under evaluation
# can write there too, so these files are untrusted: each entry is parsed as a plain value
# of a known type, never evaluated, and only read from a small regular file (a symlink would
# be resolved on the host, and reading from a FIFO could block forever).

const output_size_limit = 1024

# the contents of the output entry `entry`, or `nothing` if the sandbox did not write it
function read_output_entry(dir::String, entry::String)
    flags = Base.Filesystem.JL_O_RDONLY | Base.Filesystem.JL_O_NOFOLLOW |
            Base.Filesystem.JL_O_NONBLOCK | Base.Filesystem.JL_O_CLOEXEC
    file = try
        Base.Filesystem.open(joinpath(dir, entry), flags)
    catch err
        err isa Base.IOError || rethrow()
        err.code == Base.UV_ENOENT && return nothing
        err.code == Base.UV_ELOOP && error("it is a symbolic link")
        rethrow()
    end
    try
        isfile(stat(file)) || error("it is not a regular file")
        data = read(file, output_size_limit + 1)
        length(data) > output_size_limit &&
            error("it is larger than $output_size_limit bytes")
        return String(data)
    finally
        close(file)
    end
end

"""
    read_output(dir, config::Configuration, pkg::Package)

Read the results that the evaluation of `pkg` reported through its output directory `dir`.
Entries that are missing or invalid get a default value; invalid ones also cause a warning.
"""
function read_output(dir::String, config::Configuration, pkg::Package)
    function entry(name, parse, default)
        try
            str = read_output_entry(dir, name)
            str === nothing && return default
            value = parse(strip(str))
            value === nothing && error("could not parse $(repr(str))")
            return value
        catch err
            @warn "Ignoring the $name output of $(pkg.name) on $(config.name): $(sprint(showerror, err))"
            return default
        end
    end
    nonnegative(x) = x !== nothing && isfinite(x) && x >= 0 ? x : nothing
    # the evaluation script only changes the goal when it loads a package without tests
    parse_goal(str) = (goal = Symbol(str)) in (config.goal, :load) ? goal : nothing

    return (; installed    = entry("installed", s -> tryparse(Bool, s), false),
              goal         = entry("goal", parse_goal, config.goal),
              version      = entry("version", s -> tryparse(VersionNumber, s), missing),
              duration     = entry("duration", s -> nonnegative(tryparse(Float64, s)), 0.0),
              input_output = entry("input_output", s -> nonnegative(tryparse(Int, s)), 0),
              peak_rss     = entry("peak_rss", s -> nonnegative(tryparse(Int, s)), 0))
end

"""
    evaluate_package(config::Configuration, pkg; use_cache=true, kwargs...)

Evaluate a single package `pkg` inside of a sandbox according to `config`. The `use_cache`
argument determines whether the package can use the caches shared across jobs (which may be
a cause of issues).

Refer to `evaluate_script`[@ref] for more possible `keyword arguments.
"""
function evaluate_package(config::Configuration, pkg::Package; use_cache::Bool=true,
                          use_compilecache::Bool=use_cache,
                          export_dir::Union{Nothing,String}=nothing,
                          mounts::Dict{String,String}=Dict{String,String}(),
                          env::Dict{String,String}=Dict{String,String}(), kwargs...)
    # some options should have been handled already
    @assert config.rr in [RREnabled, RRDisabled]

    mounts = copy(mounts)
    env = copy(env)

    # make room before we add to the temporary disk
    ensure_tempdisk_space()

    if config.compiled
        return evaluate_compiled_test(config, pkg; use_cache, kwargs...)
    end

    name = "$(pkg.name)-$(config.name)-$(randstring(rng))"

    # we create our own workdir so that we can reuse it
    workdir = mktempdir(prefix="pkgeval_$(pkg.name)_")
    try

        # caches are mutable, so they can get corrupted during a run. that's why it's possible
        # to run without them (in case of a retry), and is also why we set them up here rather
        # than in `sandboxed_julia` (because we know we've verified caches before entering here)
        if use_cache
            depot_dir = joinpath(config.home, ".julia")

            # seal evaluations skip the machine-shared compilecache in both
            # directions: sealed artifacts must link against canonical (published)
            # dependency files only, not whatever this machine's test jobs
            # scavenged (see PkgEvalFarm's docs/sealing.md)
            if use_compilecache
                shared_compilecache = get_compilecache(config)
                mounts[joinpath(depot_dir, "compiled")] = shared_compilecache
            end

            shared_packages = joinpath(storage_dir, "packages")
            mounts[joinpath(depot_dir, "packages")] = shared_packages

            shared_artifacts = joinpath(storage_dir, "artifacts")
            mounts[joinpath(depot_dir, "artifacts")] = shared_artifacts
        end

        # structured output will be written to the /output directory. this is to avoid having to
        # parse log output, which is fragile. a simple pipe would be sufficient, but Julia
        # doesn't export those, and named pipes aren't portable to all platforms.
        output_dir = joinpath(workdir, "output")
        mkdir(output_dir)
        mounts["/output:rw"] = output_dir

        # launch the test script that's part of this repository
        mounts["/PkgEval.jl:ro"] = dirname(@__DIR__)
        args = `"/PkgEval.jl/scripts/evaluate.jl" $config $pkg`

        total_duration = @elapsed begin
            (; log, status, reason, killed_at) = evaluate_script(config, "", args;
                                                                 name, workdir, mounts, env,
                                                                 kwargs...)
        end
        log *= "\n"

        # parse structured output
        output = read_output(output_dir, config, pkg)

        # log the status and reason
        @assert status in [config.goal, :crash, :fail, :kill]
        ## a package without tests is loaded instead of tested, so its success is a load
        if status === config.goal
            status = output.goal
        end
        ## HACK: sometimes Julia (or the container) fails to exit, even though we finished
        ##       testing, resulting in an inactivity kill. similarly, an evaluation can
        ##       finish during the time limit's SIGUSR1 grace window, i.e., after the kill
        ##       decision but before the actual SIGTERM. detect and override such cases.
        if status === :kill && (reason === :inactivity || reason === :time_limit)
            if occursin("Testing completed after", log)
                status = :test
                reason = missing
                log *= "PkgEval terminated, but package had successfully tested; overriding.\n"
            elseif occursin("Loading completed after", log)
                status = :load
                reason = missing
                log *= "PkgEval terminated, but package had successfully loaded; overriding.\n"
            elseif occursin(r"(Loading|Testing) failed after", log)
                status = :fail
                reason = missing
                log *= "PkgEval terminated, but evaluation had failed; overriding.\n"
            end
        end
        ## tests may have failed before we killed them. that would be overlooked if we only
        ## reported the limit, so use it as the reason. the status remains a kill, because the
        ## evaluation is incomplete (and too expensive to retry)
        if status === :kill && killed_at !== nothing
            failures = reported_failures(log, killed_at)
            if failures !== nothing
                log *= "PkgEval terminated because $(reason_message(reason)), but tests had already failed; overriding.\n"
                reason = failures
            end
        end
        ## special cases where we override the status (if we didn't actively kill the process)
        if status !== :kill
            ## e.g. testing might have failed because we couldn't install the package
            if !output.installed
                status = :skip
                reason = :uninstallable
            end
            ## e.g. testing might have succeeded but there may have been an internal error
            if occursin("GC error (probable corruption)", log)
                status = :crash
                reason = :gc_corruption
            elseif occursin(r"Failed to verify .+, dumping entire module", log)
                status = :crash
                reason = :codegen
            elseif occursin("Unreachable reached", log)
                status = :crash
                reason = :unreachable
            elseif occursin("Internal error:", log)
                status = :crash
                reason = :internal
            elseif occursin(r"signal \(.+\): Abort", log) ||                # sigdie handler
                   occursin("(received signal: 6)", log)                    # Pkg log
                status = :crash
                reason = :abort
            elseif occursin(r"signal \(.+\): Segmentation fault", log) ||   # sigdie handler
                   occursin("(received signal: 11)", log)                   # Pkg log
                status = :crash
                reason = :segfault
            end
        end
        ## some crashes can be refined by looking at the log
        if status === :crash
            if reason == :segfault && occursin(r"\b(jl_|ijl_|_jl_|)gc_", log)
                reason = :gc_corruption
            end
        end
        ## in other cases we look at the log to determine a failure reason
        if status === :fail
            log *= "PkgEval failed"

            reason = if occursin("cannot open shared object file: No such file or directory", log)
                :binary_dependency
            elseif occursin(r"Package .+ does not have .+ in its dependencies", log)
                :missing_dependency
            elseif occursin(r"Package .+ not found in current path", log)
                :missing_package
            elseif occursin("failed to clone from", log) ||
                    occursin(r"HTTP/\d \d+ while requesting", log) ||
                    occursin("Could not resolve host", log) ||
                    occursin("Resolving timed out after", log) ||
                    occursin("Could not download", log) ||
                    occursin(r"Error: HTTP/\d \d+", log) ||
                    occursin("Temporary failure in name resolution", log) ||
                    occursin("listen: address already in use", log) ||
                    occursin("Could not download", log) ||
                    occursin("connect: connection refused", log)
                :network
            elseif occursin("Method overwriting is not permitted", log)
                :method_overwriting
            elseif occursin("ERROR: LoadError: syntax", log)
                :syntax
            elseif occursin("Failed to precompile", log)
                :precompile
            elseif occursin(r"Package .+ errored during testing", log)
                if occursin("Some tests did not pass", log) && occursin("0 errored", log)
                    :test_failures
                else
                    :test_errors
                end
            else
                :unknown
            end
        elseif status === :kill
            log *= "PkgEval terminated"
        elseif status === :crash
            log *= "PkgEval crashed"
        elseif status === :skip
            log *= "PkgEval skipped"
        elseif status === config.goal
            log *= "PkgEval succeeded"
        end
        log *= " after $(round(total_duration, digits=2))s"
        if reason !== missing
            log *= ": " * reason_message(reason)
        end
        log *= "\n"

        # pack-up our rr trace. this is expensive, so we only do it for failures.
        if config.rr == RREnabled && status == :crash
            # launch the bug reporting script that's part of this repository
            rr_args = `"/PkgEval.jl/scripts/report_bug.jl" $config $pkg`

            trace = joinpath(output_dir, "$(pkg.name).tar.zst")

            rr_config = Configuration(config; time_limit=config.time_limit*2)
            rr_log = evaluate_script(rr_config, "", rr_args;
                                     name, workdir, mounts, env, kwargs...).log

            # upload the trace
            # TODO: re-use BugReporting.jl
            if haskey(ENV, "PKGEVAL_RR_BUCKET")
                bucket = ENV["PKGEVAL_RR_BUCKET"]
                unixtime = round(Int, datetime2unix(now()))
                trace_unique_name = "$(pkg.name)-$(unixtime).tar.zst"
                # the package can write to the output directory too, so only upload a file
                # that is really there, and not what a symbolic link points to on the host
                if isfile(lstat(trace))
                    run(`$(s5cmd()) --log error cp -acl public-read $trace s3://$(bucket)/$(trace_unique_name)`)
                    rr_log *= "Uploaded rr trace to https://s3.amazonaws.com/$(bucket)/$(trace_unique_name)"
                else
                    rr_log *= "Testing did not produce an rr trace."
                end
            else
                rr_log *= "Testing produced an rr trace, but PkgEval.jl was not configured to upload rr traces."
            end

            # remove inaccurate rr errors (rr-debugger/rr/#3346)
            rr_log = replace(rr_log, r"\[ERROR .* Metadata of .* changed: .*\n" => "")
            log *= rr_log
        end

        # hand the produced compilecache (and the resolved dependency graph the
        # seal script wrote to /output) to the caller before the workdir goes away
        if export_dir !== nothing
            # the package can write to all of this, so leave out any symbolic link:
            # the caller reads the export on the host, where it could point at any file
            upper_depot = joinpath(workdir, "upper", "home", "pkgeval", ".julia")
            exported_compilecache = joinpath(upper_depot, "compiled")
            if isdir(lstat(upper_depot)) && isdir(lstat(exported_compilecache))
                rm(joinpath(export_dir, "compiled"); recursive=true, force=true)
                cp_regular(exported_compilecache, joinpath(export_dir, "compiled"))
            end
            for extra in ("seal_graph.toml", "seal_keys.toml")
                file = joinpath(output_dir, extra)
                isfile(lstat(file)) && cp(file, joinpath(export_dir, extra); force=true)
            end
        end

        # (cache and) clean-up output created by this package
        if use_cache
            depot_dir = joinpath(workdir, "upper", "home", "pkgeval", ".julia")
            local_compilecache = joinpath(depot_dir, "compiled")
            local_packages = joinpath(depot_dir, "packages")
            local_artifacts = joinpath(depot_dir, "artifacts")

            # verify local resources
            registry_dir = get_registry(config)
            isdir(local_packages) &&
                remove_uncacheable_packages(registry_dir, local_packages; show_status=false)
            isdir(local_artifacts) &&
                verify_artifacts(local_artifacts; show_status=false)
            use_compilecache && isdir(local_compilecache) &&
                verify_compilecache(local_compilecache; show_status=false)

            # copy new local resources (packages, artifacts, ...) to shared storage
            shared_pairs = [(local_packages, shared_packages),
                            (local_artifacts, shared_artifacts)]
            use_compilecache && push!(shared_pairs, (local_compilecache, shared_compilecache))
            lock(storage_lock) do
                for (src, dst) in shared_pairs
                    if isdir(src)
                        # Julia touches every cache file it loads and tries the newest one first.
                        # Never update existing cache files, so that other jobs' loads don't
                        # change which of several interchangeable builds is picked.
                        extra = src == local_compilecache ? `--ignore-existing` : ``
                        # NOTE: removals (whiteouts) are represented as char devices
                        run(`$(rsync()) --no-specials --no-devices --archive --quiet $extra $(src)/ $(dst)/`)
                    end
                end
            end
        end
        return (; log, status, reason,
                   version=output.version,
                   duration=output.duration,
                   input_output=output.input_output,
                   peak_rss=output.peak_rss)
    finally
        try
            chmod_recursive(workdir, 0o777) # JuliaLang/julia#47650
            rm(workdir; recursive=true)
        catch err
            @error "Unexpected error while cleaning up workdir" exception=(err, catch_backtrace())
        end
    end
end

"""
    evaluate_compiled_test(config::Configuration, pkg::Package)

Run the unit tests for a single package `pkg` (see `evaluate_package`[@ref] for details and
a list of supported keyword arguments), after first having compiled a system image that
contains this package and its dependencies.

To find incompatibilities, the compilation happens on a Debian-based runner, while testing
is performed in an Fedora container.
"""
function evaluate_compiled_test(config::Configuration, pkg::Package;
                                use_cache::Bool=true, kwargs...)

    sysimage_path = "/sysimage/sysimg.so"
    sysimage_dir = mktempdir(prefix="pkgeval_$(pkg.name)_sysimage_")
    mounts = Dict(
        dirname(sysimage_path)*":rw"    => sysimage_dir,
    )

    compile_config = Configuration(config;
        goal = :compile,
        time_limit = config.compile_time_limit,
        # don't record the compilation, only the test execution
        rr = false,
        # discover package relocatability issues by compiling in a different environment
        julia_install_dir="/usr/local/julia",
        rootfs="fedora",
        user="user",
        group="group",
        home="/home/user",
        uid=2000,
        gid=2000,
    )

    # launch the compile script that's part of this repository
    mounts["/PkgEval.jl:ro"] = dirname(@__DIR__)
    args = `"/PkgEval.jl/scripts/compile.jl" $config $pkg $sysimage_path`

    (; status, reason, log) =
        evaluate_script(compile_config, "", args; mounts, kwargs...)
    log *= "\n"

    # log the status and determine a more accurate reason from the log
    @assert status in [:compile, :crash, :fail, :kill]
    if status === :compile
        log *= "PackageCompiler succeeded"
    elseif status === :fail
        log *= "PackageCompiler failed"
        reason = :uncompilable
    elseif status === :kill
        log *= "PackageCompiler terminated"
    elseif status === :crash
        log *= "PackageCompiler crashed"
    end
    if reason !== missing
        log *= ": " * reason_message(reason)
    end
    log *= "\n"

    if status !== :compile
        rm(sysimage_dir; recursive=true)
        return (; log, status, reason, version=missing, duration=0.0)
    end

    # run the tests in the regular environment
    compile_log = log
    test_config = Configuration(config;
        compiled = false,
        julia_args = [config.julia_args..., "--sysimage", sysimage_path],
    )
    (; log, status, reason, version, duration, input_output, peak_rss) =
        evaluate_package(test_config, pkg; mounts, use_cache, kwargs...)
    log = compile_log * "\n\n" * '#'^80 * "\n" * '#'^80 * "\n\n\n" * log

    rm(sysimage_dir; recursive=true)
    return (; log, status, reason, version, duration, input_output, peak_rss)

end


# check for entries that GitTools.tree_hash doesn't handle (Pkg.jl#3365).
# chardev entries indicate a whiteout file, which isn't cacheable anyway.
function is_hasheable(path)
    try
        if islink(path)
            # we accept symlinks, but don't follow them (avoiding -ELOOP)
        elseif isdir(path)
            for entry in readdir(path; join=true)
                if !is_hasheable(entry)
                    return false
                end
            end
        elseif !isfile(path)
            return false
        end
        return true
    catch err
        @error "Encountered broken filesystem entry '$path'" exception=(err,catch_backtrace())
        return false
    end
end

function verify_artifacts(artifacts; show_status::Bool=true)
    removals = []
    removals_lock = ReentrantLock()

    # collect directories we need to check
    jobs = []
    for entry in readdir(artifacts)
        path = joinpath(artifacts, entry)

        tree_hash = tryparse(Base.SHA1, entry)
        if tree_hash === nothing
            # remove directory entries that do not look like a valid artifact
            @debug "An invalid artifact was found: $entry"
            push!(removals, path)
        else
            push!(jobs, (path, tree_hash))
        end
    end

    # determine which ones need to be removed.
    # this is expensive, so use multiple threads.
    if show_status
        isinteractive() || println("Verifying artifacts...")
    end
    p = Progress(length(jobs); desc="Verifying artifacts: ",
                 enabled=isinteractive() && show_status)
    @threads for (path, tree_hash) in jobs
        if !is_hasheable(path) || Base.SHA1(Pkg.GitTools.tree_hash(path)) != tree_hash
            # remove corrupt artifacts
            @debug "A broken artifact was found: $entry"
            lock(removals_lock) do
                push!(removals, path)
            end
        end

        next!(p)
    end

    # remove the directories
    for path in removals
        try
            rm(path; recursive=true)
        catch err
            @error "Failed to remove $path" exception=(err, catch_backtrace())
        end
    end
end

function verify_compilecache(compilecache; show_status::Bool=true)
    if show_status
        isinteractive() || println("Verifying compilecache...")
    end
    removals = String[]

    # only direct entries in the compilecache are version dirs
    version_paths = String[]
    for version in readdir(compilecache)
        path = joinpath(compilecache, version)
        if isdir(path) && contains(version, r"^v\d+\.\d+$")
            push!(version_paths, path)
        else
            @debug "A broken version directory was found: $path"
            push!(removals, path)
        end
    end

    # below that, we should only have packages
    package_paths = String[]
    for version_path in version_paths, package in readdir(version_path)
        path = joinpath(version_path, package)
        if isdir(path)
            push!(package_paths, path)
        else
            @debug "A broken package directory was found: $path"
            push!(removals, path)
        end
    end

    # below that, we should only have specific files
    for package_path in package_paths
        for file in readdir(package_path)
            path = joinpath(package_path, file)
            if !isfile(path) || !endswith(file, r"\.(ji|so)"i)
                @debug "A broken file was found: $path"
                push!(removals, path)
            end
        end
    end

    # remove the directories
    for path in removals
        try
            rm(path; recursive=true)
        catch err
            @error "Failed to remove $path" exception=(err, catch_backtrace())
        end
    end
end

function remove_uncacheable_packages(registry, package_dir; show_status::Bool=true)
    removals = String[]

    # only direct entries in the package cache are package directories
    packages = String[]
    for package in readdir(package_dir)
        path = joinpath(package_dir, package)
        if isdir(path)
            push!(packages, package)
        else
            @debug "A broken package entry was found: $path"
            push!(removals, path)
        end
    end

    # below that, we should only have directories that are 4 or 5-char slugs
    jobs = []
    for package in packages, slug in readdir(joinpath(package_dir, package))
        path = joinpath(package_dir, package, slug)
        tree_hash = lookup_package_slug(registry, package, slug)
        if isdir(path) && 4 <= length(slug) <= 5 && tree_hash !== nothing
            push!(jobs, (path, package, tree_hash))
        else
            @debug "A broken slug directory was found: $path"
            push!(removals, path)
        end
    end

    # now verify the tree hashes of each package/slug directory
    removals_lock = ReentrantLock()
    if show_status
        isinteractive() || println("Verifying packages...")
    end
    p = Progress(length(jobs); desc="Verifying packages: ",
                 enabled=isinteractive() && show_status)
    @threads for (path, name, tree_hash) in jobs
        remove = false

        if ispath(joinpath(path, "deps", "build.jl"))
            # we cannot cache packages that have a build script,
            # because that would result in the build script not being run.
            @debug "Package $(name) has a build script, and cannot be cached"
            remove = true
        elseif !is_hasheable(path) || Base.SHA1(Pkg.GitTools.tree_hash(path)) != tree_hash
            # the contents of the package should match what's in the registry,
            # so that we don't cache broken checkouts or other weirdness.
            @debug "Package $(name) has been modified, and cannot be cached"
            remove = true
        end

        if remove
            lock(removals_lock) do
                push!(removals, path)
            end
        end

        next!(p)
    end

    # remove the directories
    for path in removals
        try
            rm(path; recursive=true)
        catch err
            @error "Failed to remove $path" exception=(err, catch_backtrace())
        end
    end
end


# apply the per-package adjustments (skip lists, time limit multipliers, etc.) that are
# used for every job that is part of an evaluation
function job_config(config::Configuration, pkg::Package; blacklist::Vector{String}=String[])
    ## some packages are not supported by rr
    if pkg.name in skip_rr_list
        config = Configuration(config; rr=RRDisabled)
    end
    ## retrying with rr is handled by `evaluate`; a single job either uses it or not
    config = Configuration(config; rr=(config.rr==RREnabled))
    ## grant some packages more test time
    time_multiplier = get(slow_map, pkg.name, config.rr == RREnabled ? 2 : 1)
    config = Configuration(config; time_limit=config.time_limit*time_multiplier)
    ## blacklisted packages shouldn't be tested, just installed and loaded
    ## However, if the user manually specified `goal` when invoking Nanosoldier, respect that
    if pkg.name in blacklist
        if !ismodified(config, :goal)
            config = Configuration(config; goal=:load)
        end
    end
    return config
end

"""
    evaluate_job(config::Configuration, pkg::Package; use_cache::Bool=true,
                 blacklist::Vector{String}=String[], use_skip_list::Bool=true, kwargs...)

Evaluate a single package `pkg` according to `config`, applying the same per-package
adjustments as `evaluate` does (e.g., skipping blacklisted packages, or granting more time
to packages that are known to be slow). This is useful for distributed operation, where
single jobs are handed out to worker processes.

Packages on the `skip` list in Packages.toml are not evaluated, and reported with status
`:skip` and reason `:blacklisted`. Set `use_skip_list=false` to evaluate them anyway, e.g.
when the package was requested explicitly.

Returns a named tuple `(; package, version, status, reason, duration, log, ...)` with the
same statuses and reasons as reported in the DataFrame returned by `evaluate`.

In contrast to `evaluate`, this function never retries evaluations, and does not pin the
evaluation to a specific CPU; set `cpus` in the `config` to do so.

Refer to `evaluate_package`[@ref] and `sandboxed_julia`[@ref] for more possible keyword
arguments.
"""
function evaluate_job(config::Configuration, pkg::Package; use_cache::Bool=true,
                      blacklist::Vector{String}=String[], use_skip_list::Bool=true,
                      kwargs...)
    if use_skip_list && pkg.name in skip_list && !(pkg.name in important_list)
        return (; package=pkg.name, version=missing, status=:skip, reason=:blacklisted,
                  duration=0.0, input_output=0, peak_rss=0, log=missing)
    end

    config = job_config(config, pkg; blacklist)
    (; log, status, reason, version, duration, input_output, peak_rss) =
        evaluate_package(config, pkg; use_cache, kwargs...)
    return (; package=pkg.name, version, status, reason, duration, input_output, peak_rss, log)
end

"""
    evaluate_seal(config::Configuration, pkg::Package; export_dir::String, kwargs...)

Precompile `pkg`'s test environment (goal `:seal`) without running its tests,
exporting the produced compilecache and the resolved dependency graph to
`export_dir` (`compiled/` and `seal_graph.toml`). Precompilation runs with the
exact CLI flags `Pkg.test` would use, so the artifacts are loadable by a later
test evaluation. The machine-shared compilecache is not consulted: sealed
artifacts must link only against canonical dependency files, which the caller
provides via a read-only depot mount (see PkgEvalFarm's docs/sealing.md).

Success is reported as status `:seal`; a failing precompile surfaces as the
usual failure statuses/reasons.
"""
function evaluate_seal(config::Configuration, pkg::Package; export_dir::String,
                       use_cache::Bool=true, kwargs...)
    config.compiled && error("sealing compiled-mode configurations is not supported")
    config = Configuration(config; goal=:seal)
    return evaluate_job(config, pkg; use_cache, use_compilecache=false,
                        export_dir, kwargs...)
end

"""
    evaluate_derive(config::Configuration, pkg::Package;
                    export_dir::String, pins_file::String, kwargs...)

Execute a derivation (PkgEvalFarm docs/sealing.md, stage 2): reproduce a
requester's exact environment — every closure package pinned via `pins_file`,
a TOML of `uuid => {name, uuid, version}` mounted at /derive_pins.toml — and
precompile `pkg`'s *package* environment (no TestEnv: the requester wanted it
as a dependency). Same export and compilecache semantics as `evaluate_seal`.
"""
function evaluate_derive(config::Configuration, pkg::Package; export_dir::String,
                         pins_file::String, use_cache::Bool=true,
                         mounts::Dict{String,String}=Dict{String,String}(), kwargs...)
    config.compiled && error("deriving compiled-mode configurations is not supported")
    config = Configuration(config; goal=:derive)
    mounts = merge(mounts, Dict("/derive_pins.toml:ro" => pins_file))
    return evaluate_job(config, pkg; use_cache, use_compilecache=false,
                        export_dir, mounts, kwargs...)
end

"""
    evaluate(configs::Vector{Configuration}, [packages::Vector{Package}];
             ninstances=Sys.CPU_THREADS, retry::Bool=true, validate::Bool=true,
             blacklist::Vector{String}, use_skip_list::Bool=true, kwargs...)

Evaluate `packages` using `configs`. If no packages are specified, default to evaluating all
packages in the configured registry. The configurations can be specified as an array, or as
a dictionary where the key can be used to name the configuration (and more easily identify
it in the output dataframe).

The `ninstances` keyword argument determines how many packages are evaluated in parallel;
`retry` determines whether packages that did not fail on all configurations are retries;
`validate` enables validation of artifact and package caches before evaluating.

By default, packages are evaluated by running their tests. If a package is part of the
`blacklist`, testing is skipped and only installation and loadability is evaluated.
Packages on the `skip` list in Packages.toml are not evaluated at all, unless
`use_skip_list=false` is passed.

Refer to `evaluate_package`[@ref] and `sandboxed_julia`[@ref] for more possible keyword
arguments.
"""
function evaluate(configs::Vector{Configuration}, packages::Vector{Package}=Package[];
                  ninstances::Integer=Sys.CPU_THREADS, retry::Bool=true,
                  validate::Bool=true, blacklist::Vector{String}=String[],
                  use_skip_list::Bool=true, kwargs...)
    result = DataFrame(configuration = String[],
                       package = String[],
                       version = Union{Missing,VersionNumber}[],
                       status = Symbol[],
                       reason = Union{Missing,Symbol}[],
                       duration = Float64[],
                       input_output = Int[],
                       peak_rss = Int[],
                       log = Union{Missing,String}[])
    skips = similar(result)

    # determine the packages to test
    registry_configs = unique(config->config.registry, values(configs))
    compatible_packages = intersect(values.(map(get_packages, registry_configs))...)
    if isempty(packages)
        # only test packages for which the latest version is compatible with all configs
        packages = compatible_packages
    else
        # augment the packages with a version to ensure we test the same thing everywhere
        package_map = Dict(package.name => package for package in compatible_packages)
        packages = map(packages) do package
            if package.version !== nothing || package.rev !== nothing || package.url !== nothing
                # don't discard an explicitly-requested version
                package
            elseif haskey(package_map, package.name)
                Package(package; version=package_map[package.name].version)
            else
                # couldn't find a compatible version in the registry...
                for config in configs
                    push!(skips, [config.name, package.name, missing,
                                  :skip, :uninstallable, 0, 0, 0, missing])
                end
                nothing
            end
        end
        packages = filter(!isnothing, packages)
    end

    # ensure the configurations have unique names
    config_names = map(config->config.name, configs) |> unique
    if length(config_names) != length(configs)
        error("Configurations must have unique names; got $(length(configs)) configurations, but only $(length(config_names)) name(s): $(join(config_names, ", "))")
    end

    # validate the package and artifact caches (which persist across evaluations)
    if validate
        registry_dir = get_registry(first(values(configs)))
        package_dir = joinpath(storage_dir, "packages")
        remove_uncacheable_packages(registry_dir, package_dir)
        artifact_dir = joinpath(storage_dir, "artifacts")
        verify_artifacts(artifact_dir)
    end

    # determine the jobs to run
    jobs = Job[]
    for config in configs, package in packages
        job = if package.name in skip_rr_list
            config′ = Configuration(config; rr=RRDisabled)
            Job(config′, package, true)
        else
            Job(config, package, true)
        end
        push!(jobs, job)
    end

    # sort the jobs
    try
        # ... by number of dependencies, hopefully increasing cache reuse
        deps = package_dependencies(first(values(configs)))
        ndeps(pkg) = haskey(deps, pkg.name) ? length(deps[pkg.name]) : typemax(Int)
        sort!(jobs, by=job->ndeps(job.package), rev=true)
    catch err
        @error "Could not sort jobs" exception=(err, catch_backtrace())
        shuffle!(jobs)
    end

    # pre-filter the jobs for packages we'll skip to get a better ETA
    jobs = filter(jobs) do job
        if job.package.name in important_list
            # important packages we always test
            return true
        elseif endswith(job.package.name, "_jll")
            # JLLs we ignore completely; it's not useful to include them in the skip count
            return false
        elseif use_skip_list && job.package.name in skip_list
            push!(skips, [job.config.name, job.package.name, missing,
                          :skip, :blacklisted, 0, 0, 0, missing])
            return false
        else
            return true
        end
    end

    njobs = length(jobs)
    ninstances = min(njobs, ninstances)
    running = Vector{Any}(missing, ninstances)
    tasks = Task[]

    done = false
    function stop_work()
        if !done
            done = true
            for task in tasks
                task == current_task() && continue
                Base.istaskdone(task) && continue
                try; schedule(task, InterruptException(); error=true); catch; end
            end
        end
    end

    # Workers
    p = Progress(njobs; desc="Running tests: ", enabled=isinteractive())
    for i = 1:ninstances
        push!(tasks, @async begin
            try
                while !isempty(jobs) && !done
                    job = pop!(jobs)

                    # determine how to evaluate this package
                    pinned_config = Configuration(job.config; cpus=[i-1])
                    main_config = job_config(pinned_config, job.package; blacklist)

                    # evaluate the package
                    running[i] = (; config=main_config, job.package, time=time())
                    (; log, status, reason, version, duration, input_output, peak_rss) =
                        evaluate_job(pinned_config, job.package; job.use_cache,
                                     blacklist, use_skip_list, kwargs...)

                    if retry
                        # early retry: rerun crashes under rr to see if we can get a trace
                        if status === :crash && job.config.rr == RREnabledOnRetry
                            rr_config = Configuration(main_config; rr=true)
                            running[i] = (; config=rr_config, job.package, time=time())
                            rr_results = evaluate_package(rr_config, job.package;
                                                          job.use_cache, kwargs...)

                            # if the rr test crashed in the same way, use that evaluation
                            if rr_results.status === status && rr_results.reason === reason
                                # NOTE: we only use the rr log, as other metrics should be
                                #       either identical, or not comparable (e.g., duration)
                                log = rr_results.log
                            else
                                log *= "\n\n" * '#'^80 * "\n# Bug reporting\n#\n\n"
                                log *= """The package crashed during testing (reason=$reason), but PkgEval was unable to
                                          reproduce the crash under rr (status=$(rr_results.status), reason=$(rr_results.reason)).

                                          For debugging, here is the tail end of the rr log:"""
                                log *= "\n\n"
                                for line in last(eachline(IOBuffer(rr_results.log)), 100)
                                    log *= "> $line\n"
                                end
                            end
                        end
                    end

                    push!(result, [job.config.name, job.package.name,
                                   version, status, reason, duration, input_output, peak_rss, log])

                    if retry
                        # late retry: when done testing a package, re-test failures.
                        package_results = result[result.package .== job.package.name, :]
                        if nrow(package_results) == length(configs)
                            failures = filter(package_results) do row
                                row.status === :fail
                                # we don't retry crashes, because their errors are valuable.
                                # we also don't consider kills (i.e., timeouts or stalls)
                                # because those are too expensive to retry.
                            end
                            ## if we only have a single configuration, retry every failure
                            retry_worthy = length(configs) == 1
                            ## otherwise only retry if we didn't fail all configurations
                            ## (to double-check those configurations introduced the failure)
                            retry_worthy |= nrow(failures) != length(configs)
                            ## also retry if the kind of failure is different across configs
                            retry_worthy |= length(unique(failures.status)) > 1 ||
                                            length(unique(failures.reason)) > 1
                            if retry_worthy
                                for row in eachrow(failures)
                                    # retry the failed job in a pristine environment
                                    config = configs[findfirst(config->config.name == row.configuration, configs)]
                                    push!(jobs, Job(config, job.package, false))
                                end

                                # XXX: this needs a proper API in ProgressMeter.jl
                                #      (maybe an additional argument to `update!`)
                                njobs += nrow(failures)
                                p.n = njobs
                            end
                        end
                    end
                end
            catch err
                # XXX: why do we still need to catch InterruptException here?
                #      it should be handled by the manual @sync below.
                #      removing this results in exceptions in unrelated code,
                #      e.g., during the `combine` at the end.
                isa(err, InterruptException) || rethrow(err)
            finally
                running[i] = nothing
            end
        end)
    end

    # Printer
    push!(tasks, @async begin
        start = time()
        sleep_time = 1
        while !done
            if isinteractive()
                function showvalues()
                    # known statuses
                    # NOTE: we filtered skips, so don't need to report them here
                    l = count(==(:load),    result[!, :status])
                    t = count(==(:test),    result[!, :status])
                    f = count(==(:fail),    result[!, :status])
                    c = count(==(:crash),   result[!, :status])
                    k = count(==(:kill),    result[!, :status])

                    [(:loaded, l), (:tested, t), (:failed, f), (:crashed, c), (:killed, k)]
                end
                update!(p, nrow(result); showvalues)
                sleep(sleep_time)
            else
                remaining_jobs = njobs - nrow(result)   # `jobs` doesn't include running
                print("Running tests: $remaining_jobs remaining")

                # for a more truthful ETA, we assume packages that are running will time out
                actually_running = filter(x->x !== nothing && x !== missing, running)
                ## calculate an ETA based on the jobs that aren't currently running
                elapsed_time = time() - start
                idle_jobs = njobs - length(actually_running)
                est_total_time = idle_jobs * elapsed_time / nrow(result)
                ## add the time it takes to run the latest job until it times out
                if !isempty(actually_running)
                    latest_job = actually_running[findmax(x->x.time, actually_running)[2]]
                    est_total_time += latest_job.config.time_limit[] -
                                      (time() - latest_job.time)
                end

                if 0 <= est_total_time <= typemax(Int)
                    eta_sec = round(Int, est_total_time - elapsed_time )
                    eta = durationstring(eta_sec)
                    print(" (ETA: $eta)")
                end

                println()
                sleep(sleep_time)

                # don't flood the logs
                if sleep_time < 300
                    sleep_time *= 1.5
                end
            end
        end
    end)

    # Keyboard monitor (for more reliable CTRL-C handling)
    if isa(stdin, Base.TTY)
        # NOTE: `pushfirst!` since we **really** want this task to complete
        pushfirst!(tasks, @async begin
            term = REPL.Terminals.TTYTerminal("xterm", stdin, stdout, stderr)
            REPL.Terminals.raw!(term, true)
            try
                while !done
                    c = read(term, Char)
                    if c == '\x3'
                        println("Caught Ctrl-C, stopping...")
                        stop_work()
                        break
                    elseif c == '?'
                        println("Currently running: ",
                                join(map(x->x.package.name, filter(!isnothing, running)), ", "))
                    end
                end
            finally
                REPL.Terminals.raw!(term, false)
            end
        end)
    end

    # monitor tasks for failure so that each one doesn't need a try/catch + stop_work()
    try
        while true
            if any(istaskfailed, tasks)
                println("Caught an error, stopping...")
                break
            elseif all(istaskdone, tasks) || all(isnothing, running)
                break
            end
            sleep(1)
        end
    catch err
        # in case the sleep got interrupted
        isa(err, InterruptException) || rethrow()
    finally
        finish!(p)
        stop_work()
    end
    ## `wait()` to actually catch any exceptions
    for task in tasks
        try
            wait(task)
        catch err
            while isa(err, TaskFailedException)
                err = current_exceptions(err.task)[1].exception
            end
            isa(err, InterruptException) || rethrow()
        end
    end

    # remove duplicates from retrying, keeping only the last result
    if !isempty(result)
        nresults = nrow(result)
        result = combine(groupby(result, [:configuration, :package]), last)
        if nrow(result) != nresults
            println("Removed $(nresults - nrow(result)) duplicate evaluations that resulted from retrying tests.")
        end
    end

    append!(result, skips)
    return result
end
