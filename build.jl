# Build libkaoscleaner into kaos_binaries/:  julia build.jl
const TARGET_THREADS = parse(Int, get(ENV, "JULIA_NUM_THREADS", "4"))
if Threads.nthreads() < TARGET_THREADS && get(ENV, "KAOS_REEXEC", "0") != "1"
    ENV["KAOS_REEXEC"] = "1"
    cmd = `$(Base.julia_cmd()) --threads=$TARGET_THREADS $(@__FILE__) $(ARGS)`
    exit(run(ignorestatus(cmd)).exitcode)
end

import Pkg

const PKG = joinpath(@__DIR__, "julia", "KaosCleaner.jl")
const OUT = joinpath(@__DIR__, "kaos_binaries")

Pkg.activate(joinpath(@__DIR__, "build"))
proj_deps = keys(Pkg.project().dependencies)
if !("KaosCleaner" in proj_deps) || !("PackageCompiler" in proj_deps)
    Pkg.develop(path=PKG)
    Pkg.add("PackageCompiler")
end
Pkg.instantiate()

using PackageCompiler, Artifacts

create_library(PKG, OUT;
    lib_name="libkaoscleaner",
    precompile_execution_file=joinpath(@__DIR__, "build", "precompile.jl"),
    header_files=[joinpath(@__DIR__, "include", "kaoscleaner.h")],
    julia_init_c_file=[PackageCompiler.default_julia_init(), joinpath(@__DIR__, "build", "kaos_init.c")],
    julia_init_h_file=[PackageCompiler.default_julia_init_header()],
    cpu_target=get(ENV, "KAOS_CPU_TARGET", "native"),
    filter_stdlibs=true,
    sysimage_build_args=get(ENV, "KAOS_STRIP", "metadata") == "none" ? `` : `--strip-metadata`,
    force=true,
)

# Remove CSV.jl's non-lazy testfiles artifact (unused at runtime)
deps = Pkg.dependencies()
csv = only(d for d in values(deps) if d.name == "CSV")
for toml in (joinpath(csv.source, "Artifacts.toml"), joinpath(csv.source, "test", "Artifacts.toml"))
    isfile(toml) || continue
    meta = Artifacts.artifact_meta("testfiles", toml)
    if meta !== nothing && haskey(meta, "git-tree-sha1")
        rm(joinpath(OUT, "share", "julia", "artifacts", meta["git-tree-sha1"]); recursive=true, force=true)
    end
end

# Bundle licenses for Julia and KaosCleaner's transitive dependencies only
licenses = joinpath(OUT, "share", "licenses")
rm(licenses; recursive=true, force=true)
mkpath(joinpath(licenses, "julia"))
cp(joinpath(Sys.BINDIR, "..", "LICENSE.md"), joinpath(licenses, "julia", "LICENSE.md"); force=true)

bundled = Set{Base.UUID}()
todo = [only(u for (u, d) in deps if d.name == "KaosCleaner")]
while !isempty(todo)
    u = pop!(todo)
    u in bundled && continue
    push!(bundled, u)
    append!(todo, values(deps[u].dependencies))
end
for u in bundled
    dep = deps[u]
    (dep.source === nothing || !isdir(dep.source)) && continue
    for file in readdir(dep.source)
        if occursin(r"^(licen[cs]e|copying)"i, file) && isfile(joinpath(dep.source, file))
            mkpath(joinpath(licenses, dep.name))
            cp(joinpath(dep.source, file), joinpath(licenses, dep.name, file); force=true)
        end
    end
end

# Relocatable pkg-config file
version = Pkg.TOML.parsefile(joinpath(PKG, "Project.toml"))["version"]
mkpath(joinpath(OUT, "lib", "pkgconfig"))
write(joinpath(OUT, "lib", "pkgconfig", "kaoscleaner.pc"), """
prefix=\${pcfiledir}/../..
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: kaoscleaner
Description: CSV cleaning engine (compiled Julia) with an Arrow C Data Interface API
URL: https://github.com/rainerrodrigues/KaosCleaner
Version: $version
Libs: -L\${libdir} -lkaoscleaner$(Sys.iswindows() ? "" : " -Wl,-rpath,\${libdir}")
Cflags: -I\${includedir}
""")

# Strip debug info once across all real shared binaries
function strip_command()
    if Sys.iswindows()
        exe = joinpath(dirname(first(PackageCompiler.get_compiler_cmd().exec)), "strip.exe")
        return isfile(exe) ? exe : nothing
    end
    return Sys.which("strip")
end

strip_exe = strip_command()
if strip_exe !== nothing
    if Sys.isapple()
        lib = joinpath(OUT, "lib", "libkaoscleaner.dylib")
        isfile(lib) && run(`$strip_exe -S $lib`)
    else
        libdirs = Sys.iswindows() ? [joinpath(OUT, "bin")] : [joinpath(OUT, "lib"), joinpath(OUT, "lib", "julia")]
        shared = Sys.iswindows() ? r"\.dll$"i : r"\.so(\.|$)"
        magic = Sys.iswindows() ? b"MZ" : b"\x7fELF"
        for dir in libdirs
            isdir(dir) || continue
            for file in readdir(dir; join=true)
                (islink(file) || !isfile(file) || !occursin(shared, basename(file))) && continue
                open(io -> read(io, length(magic)), file) == magic || continue
                success(`$strip_exe --strip-debug $file`) || @warn "could not strip $file"
            end
        end
    end
end

# Fix macOS rpaths idempotently and re-sign for Apple Silicon
if Sys.isapple()
    lib = joinpath(OUT, "lib", "libkaoscleaner.dylib")
    otool_out = read(`otool -l $lib`, String)
    for rp in ("@loader_path", "@loader_path/julia")
        occursin("path $rp ", otool_out) || run(`install_name_tool -add_rpath $rp $lib`)
    end
    run(`codesign --force --sign - $lib`)
end
