include("common.jl")

config = eval(Meta.parse(ARGS[1]))
pkg = eval(Meta.parse(ARGS[2]))

println("Package evaluation to $(config.goal) $(pkg.name) on Julia $VERSION ($(Base.GIT_VERSION_INFO.commit_short)) started at ", now(UTC))


print("\n\n", '#'^80, "\n# Set-up\n#\n\n")

t0 = cpu_time()

deps = String[]

if config.goal in (:test, :seal)
    # :seal precompiles the *test* environment too: the artifacts exist to
    # warm a later `Pkg.test` of this package
    push!(deps, "TestEnv")
end

if config.rr == RREnabled
    push!(deps, "BugReporting")

    # instead of using --bug-report, we'll load BugReporting manually, because
    # by default we can't access any unrelated package from within the sandbox
    # created by Pkg, resulting in re-installation and compilation of BugReporting.
    open("bugreport.jl", "w") do io
        # loading an unrelated package like this is normally a bad thing to do,
        # because the versions of BugReporting.jl's dependencies may conflict with
        # the dependencies of the package under evaluation. However, in the session
        # where we load BugReporting.jl we'll never actually load the package we
        # want to test, only re-start Julia under rr, so this should be fine.
        println(io, """
            project = Base.active_project()

            prepend!(LOAD_PATH, $(repr(LOAD_PATH)))
            using Pkg

            Pkg.activate("pkgeval"; shared=true)
            using BugReporting

            Pkg.activate(project)
        """)

        # this code is essentially what --bug-report from InteractiveUtils does
        println(io, """
            ENV["ENABLE_GDBLISTENER"] = "1"
            println("Switching execution to under rr")
            BugReporting.make_interactive_report("rr-local", ARGS)
            exit(0)
        """)
    end
end

function install_pkgeval_deps()
    println("Installing PkgEval dependencies (", join(deps, ", "), ")...")

    # we install PkgEval dependencies in a separate environment
    Pkg.activate("pkgeval"; shared=true)

    Pkg.add(deps)
end

if !isempty(deps)
    try
        capture_pkg_output(install_pkgeval_deps)
    finally
        Pkg.activate()
    end
end

# load and test jobs use a temporary environment, like `Pkg.test` does, so that cache
# files built here get a name unique to this job instead of colliding with other jobs' builds
if config.goal in (:load, :test)
    Pkg.activate(; temp=true)
end

# generating package images is really expensive, without much benefit (for PkgEval)
# so determine here if we need to disable them using additional CLI args
# (we can't do this externally because of JuliaLang/Pkg.jl#3737)
julia_args = String[]

# Enable bounds-checking
# Needed because after https://github.com/JuliaLang/Pkg.jl/pull/4494, Pkg.test() no
# longer enables bounds-checking.
push!(julia_args, "--check-bounds=yes")

# --pkgimages and/or --compiled-modules
if VERSION < v"1.9-beta1" || (v"1.10-" <= VERSION < v"1.10.0-DEV.204")
    # we don't support pkgimages yet
elseif any(startswith("--pkgimages"), config.julia_args)
    # the user specifically requested pkgimages
else
    if VERSION >= v"1.11-DEV.1119"
        # we can selectively disable pkgimages while allowing reuse of existing ones
        push!(julia_args, "--pkgimages=existing")
    elseif VERSION >= v"1.11-DEV.123"
        # we can only selectively disable all compilation caches. this isn't ideal,
        # but at this point in time (where many stdlibs have been moved out of the
        # system image) it's strictly better than using `--pkgimages=no`
        push!(julia_args, "--compiled-modules=existing")
    else
        # completely disable pkgimages
        push!(julia_args, "--pkgimages=no")
    end
end

# forward all user-provided flags to `Pkg.test` to ensure the test environment uses them.
# we need to do so because Pkg inserts its own flags we want to be able to override (e.g.,
# `--check-bounds`), and because its use of `Base.julia_cmd()` doesn't include all flags
# passed to the current Julia process (e.g. `--inline`).
append!(julia_args, config.julia_args)
julia_args = Cmd(julia_args)

println("\nSet-up completed after $(elapsed(t0))")


print("\n\n", '#'^80, "\n# Installation\n#\n\n")

t0 = cpu_time()
try
    spec = convert(Pkg.Types.PackageSpec, pkg)
    println("Installing $(spec.name)...")
    if config.goal === :derive && isfile("/derive_pins.toml")
        # derivation executions (docs/sealing.md, stage 2) reproduce a
        # requester's exact environment: every package in the closure is
        # pinned, so resolution has one answer and the materialized dep
        # artifacts validate
        import TOML
        pins = Pkg.Types.PackageSpec[]
        for (_, info) in TOML.parsefile("/derive_pins.toml")
            # want-derived pins carry no name; uuid+version identify fully.
            # an entry without a version (stdlib trigger of an extension)
            # still needs to be a direct dep, just unpinned
            name = get(info, "name", nothing)
            version = get(info, "version", nothing)
            kwargs = (; uuid=Base.UUID(info["uuid"]),)
            name !== nothing && (kwargs = (; kwargs..., name))
            version !== nothing && (kwargs = (; kwargs..., version=VersionNumber(version)))
            push!(pins, Pkg.Types.PackageSpec(; kwargs...))
        end
        println("Pinning $(length(pins)) package(s) for derivation...")
        if get(ENV, "PKGEVAL_DERIVE_EXT", "0") == "1"
            # the unit is a package extension: not addable itself — installing
            # its parent and triggers (all among the pins) makes Pkg compile it
            Pkg.add(pins)
        else
            Pkg.add([pins; spec])
        end
    else
        Pkg.add(spec)
    end

    println("\nInstallation completed after $(elapsed(t0))")
    write_output("installed", true)
catch
    println("\nInstallation failed after $(elapsed(t0))\n")
    write_output("installed", false)
    rethrow()
finally
    # even if a package fails to install, it may have been resolved
    # (e.g., when the build phase errors)
    for package_info in values(Pkg.dependencies())
        if package_info.name == pkg.name
            # unversioned stdlibs have no version to report
            package_info.version === nothing ||
                write_output("version", package_info.version)
            break
        end
    end
end

# a package without a test/runtests.jl file can't be tested, but it can still be
# precompiled and loaded, which catches a Julia change breaking it. only meaningful
# (and only *computable*) for test goals: an extension unit under :derive is not in
# the load path, so find_package returns nothing
goal = config.goal
if goal === :test
    src = Base.find_package(pkg.name)
    runtests = src === nothing ? nothing :
               joinpath(dirname(src), "..", "test", "runtests.jl")
    if runtests === nothing || !isfile(runtests)
        println("\nPackage $(pkg.name) has no `test/runtests.jl` file; loading it instead of testing.")
        goal = :load
        write_output("goal", goal)
    end
end

is_stdlib = any(Pkg.Types.stdlibs()) do (uuid,stdlib)
    name = isa(stdlib, String) ? stdlib : first(stdlib)
    name == pkg.name
end
if is_stdlib
    println("\n$(pkg.name) is a standard library in this Julia build.")

    # we currently only support testing the embedded version of stdlib packages
    if pkg.version !== nothing || pkg.url !== nothing || pkg.rev !== nothing
        error("Packages that are standard libraries can only be tested using the embedded version.")
    end
end


if (config.precompile || goal in (:seal, :derive)) && !is_stdlib
print("\n\n", '#'^80, "\n# Precompilation\n#\n\n")

# we run with JULIA_PKG_PRECOMPILE_AUTO=0 to avoid precompiling on Pkg.add,
# because we can't use the generated images for Pkg.test which uses different
# options (i.e., --check-bounds=yes). however, to get accurate test timings,
# we *should* precompile before running tests, so we do that here manually.

t0 = cpu_time()
try
    script = joinpath(@__DIR__, "precompile.jl")
    # we need to make sure to match the test environment, or at least
    # with respect to CLI flags that affect precompilation caching.
    # that means enabling bounds checking; other CLI flags that affect
    # precompilation caching (debug & opt level, inlining) should either
    # be set to the default, or customized through `julia_args`.
    # see Pkg.jl's `gen_subprocess_cmd` for more details.
    run(```
        $(Base.julia_cmd())
        --check-bounds=yes
        --inline=$(Bool(Base.JLOptions().can_inline) ? "yes" : "no")
        $(julia_args)
        $script $config $pkg $(dirname(Base.active_project()))
    ```)

    println("\nPrecompilation completed after $(elapsed(t0))")
catch
    println("\nPrecompilation failed after $(elapsed(t0))\n")
    # for seal/derivation evaluations, precompilation *is* the job
    config.goal in (:seal, :derive) && rethrow()
finally
    if config.goal in (:seal, :derive)
        write_output("duration", cpu_time()-t0)
    end
end
end


if goal === :load
print("\n\n", '#'^80, "\n# Loading\n#\n\n")

t0 = cpu_time()
io0 = io_bytes()
try
    # we load the package in a session mimicking Pkg's sandbox,
    # because that's what we previously precompiled the package for.
    println("Loading $(pkg.name)...")
    run(```$(Base.julia_cmd())
           --check-bounds=yes
           --inline=$(Bool(Base.JLOptions().can_inline) ? "yes" : "no")
           $(julia_args)
           --project=$(dirname(Base.active_project()))
           -e $("using $(pkg.name)")```)

    println("\nLoading completed after $(elapsed(t0))")
catch
    println("\nLoading failed after $(elapsed(t0))\n")
    rethrow()
finally
    write_output("duration", cpu_time()-t0)
    write_output("input_output", io_bytes()-io0)
    write_output("peak_rss", peak_rss())
end
end


if goal === :test
print("\n\n", '#'^80, "\n# Testing\n#\n\n")

t0 = cpu_time()
io0 = io_bytes()
try
    if config.rr == RREnabled
        Pkg.test(pkg.name; julia_args=`$julia_args --load bugreport.jl`)
    else
        Pkg.test(pkg.name; julia_args)
    end

    println("\nTesting completed after $(elapsed(t0))")
catch
    println("\nTesting failed after $(elapsed(t0))\n")
    rethrow()
finally
    write_output("duration", cpu_time()-t0)
    write_output("input_output", io_bytes()-io0)
    write_output("peak_rss", peak_rss())
end
end
