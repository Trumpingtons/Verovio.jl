# Writes Artifacts.toml for the libraries BinaryBuilder made in a folder, as they are published in a
# release of Verovio.jl: `julia deps/artifacts.jl <folder> <release tag>`. Uses only Julia's standard
# libraries.
using Pkg, SHA
import Base.BinaryPlatforms: Platform

folder, release = ARGS
toml = joinpath(dirname(@__DIR__), "Artifacts.toml")
isfile(toml) && rm(toml)
for file in sort(readdir(folder))
    m = match(r"^Verovio\.v[0-9.]+\.(?<triplet>.+)\.tar\.gz$", file)
    m === nothing && continue
    path = joinpath(folder, file)
    sha256 = bytes2hex(open(SHA.sha256, path))
    tree = mktempdir() do dir
        Pkg.PlatformEngines.unpack(path, dir)
        Base.SHA1(Pkg.GitTools.tree_hash(dir))
    end
    platform = parse(Platform, m[:triplet])
    url = "https://github.com/Trumpingtons/Verovio.jl/releases/download/$(release)/$(file)"
    Pkg.Artifacts.bind_artifact!(toml, "libverovio", tree; platform, download_info = [(url, sha256)], force = true)
    println(m[:triplet], " ", tree)
end
