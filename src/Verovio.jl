"""
    Verovio

Julia interface to Verovio, the library of the RISM Digital Center that engraves music
notation: it reads MEI, MusicXML, Humdrum, ABC, Plaine & Easie and other encodings, draws
them as SVG, and writes MEI, Humdrum, Plaine & Easie, MIDI and timemaps.

Every function takes a [`Toolkit`](@ref), which holds one loaded score and its options.

```julia
using Verovio
tk = Toolkit()
load_file!(tk, "score.mei")
svg = render_svg(tk, 1)
```
"""
module Verovio

using Artifacts: artifact_hash, artifact_path, artifact_exists
using Base64: base64decode
using CompilerSupportLibraries_jll
using JSON
using Libdl

export Toolkit, VerovioError
export version, toolkit_id, verovio_log, enable_log, enable_log_to_buffer
export load_data!, load_file!, load_zip!, set_input_from!, set_output_to!
export page_count, render_svg, save_svg, render_data
export render_mei, save_file, render_humdrum, save_humdrum, render_pae, save_pae
export render_midi, save_midi, render_timemap, save_timemap, render_expansion_map,
    save_expansion_map
export convert_humdrum_to_humdrum, convert_humdrum_to_midi, convert_mei_to_humdrum
export validate_pae, validate_pae_file
export options, default_options, available_options, option_usage, set_options!,
    reset_options!
export scale, set_scale!, resource_path, set_resource_path!, reset_xml_id_seed!
export redo_layout!, redo_pitch_positions!, select!
export page_with_element, time_for_element, times_for_element, elements_at_time,
    element_attributes, midi_values_for_element, expansion_ids_for_element,
    notated_id_for_element, descriptive_features
export edit!, edit_response, edit_status

# ------------------------------------------------------------------------------------------
# The library
# ------------------------------------------------------------------------------------------

"""
    VerovioError(message)

The error thrown when Verovio cannot do what it is asked, with Verovio's own log when it
wrote one.
"""
struct VerovioError <: Exception
    message::String
end

Base.showerror(io::IO, error::VerovioError) = print(io, "VerovioError: ", error.message)

# Every function of Verovio's C interface (tools/c_wrapper.h), looked up once, when the
# library is opened, so that a finalizer never has to take a lock to find one.
const NAMES = (
    :enableLog, :enableLogToBuffer,
    :vrvToolkit_constructorNoResource, :vrvToolkit_constructorResourcePath,
    :vrvToolkit_destructor,
    :vrvToolkit_convertHumdrumToHumdrum, :vrvToolkit_convertHumdrumToMIDI,
    :vrvToolkit_convertMEIToHumdrum,
    :vrvToolkit_edit, :vrvToolkit_editResponse, :vrvToolkit_editStatus,
    :vrvToolkit_getAvailableOptions, :vrvToolkit_getDefaultOptions,
    :vrvToolkit_getDescriptiveFeatures, :vrvToolkit_getElementAttr,
    :vrvToolkit_getElementsAtTime, :vrvToolkit_getExpansionIdsForElement,
    :vrvToolkit_getHumdrum, :vrvToolkit_getHumdrumFile, :vrvToolkit_getID, :vrvToolkit_getLog,
    :vrvToolkit_getMEI, :vrvToolkit_getMIDIValuesForElement, :vrvToolkit_getNotatedIdForElement,
    :vrvToolkit_getOptionUsageString, :vrvToolkit_getOptions, :vrvToolkit_getPageCount,
    :vrvToolkit_getPageWithElement, :vrvToolkit_getResourcePath, :vrvToolkit_getScale,
    :vrvToolkit_getTimeForElement, :vrvToolkit_getTimesForElement, :vrvToolkit_getVersion,
    :vrvToolkit_loadData, :vrvToolkit_loadFile, :vrvToolkit_loadZipDataBuffer,
    :vrvToolkit_redoLayout, :vrvToolkit_redoPagePitchPosLayout, :vrvToolkit_renderData,
    :vrvToolkit_renderToExpansionMap, :vrvToolkit_renderToExpansionMapFile,
    :vrvToolkit_renderToMIDI, :vrvToolkit_renderToMIDIFile, :vrvToolkit_renderToPAE,
    :vrvToolkit_renderToPAEFile, :vrvToolkit_renderToSVG, :vrvToolkit_renderToSVGFile,
    :vrvToolkit_renderToTimemap, :vrvToolkit_renderToTimemapFile, :vrvToolkit_resetOptions,
    :vrvToolkit_resetXmlIdSeed, :vrvToolkit_saveFile, :vrvToolkit_select,
    :vrvToolkit_setInputFrom, :vrvToolkit_setOptions, :vrvToolkit_setOutputTo,
    :vrvToolkit_setResourcePath, :vrvToolkit_setScale, :vrvToolkit_validatePAE,
    :vrvToolkit_validatePAEFile,
)

const LIBRARY = Ref{Ptr{Cvoid}}(C_NULL)
const PREFIX = Ref("")
const FUNCTIONS = Dict{Symbol,Ptr{Cvoid}}()
# Held while the library is opened and while a toolkit is made: Verovio's constructor sets
# a default resource path that all toolkits share.
const GLOBAL_LOCK = ReentrantLock()

function library_file(prefix::AbstractString)
    if Sys.iswindows()
        return joinpath(prefix, "bin", "libverovio.dll")
    end
    joinpath(prefix, "lib", Sys.isapple() ? "libverovio.dylib" : "libverovio.so")
end

const ARTIFACTS_TOML = joinpath(dirname(@__DIR__), "Artifacts.toml")

# The folder of Verovio's library: VEROVIO_PREFIX if it is set, else the build of
# Artifacts.toml for this computer, which Pkg installs with Verovio.jl.
function library_prefix()
    prefix = get(ENV, "VEROVIO_PREFIX", "")
    isempty(prefix) || return prefix
    hash = isfile(ARTIFACTS_TOML) ? artifact_hash("libverovio", ARTIFACTS_TOML) : nothing
    hash === nothing && throw(VerovioError("Verovio.jl has no build of Verovio for this computer " *
        "($(Base.BinaryPlatforms.triplet(Base.BinaryPlatforms.HostPlatform()))): set " *
        "ENV[\"VEROVIO_PREFIX\"] to the folder Verovio is installed in, with the library in " *
        (Sys.iswindows() ? "bin" : "lib") * " and its resources in share/verovio"))
    artifact_exists(hash) || throw(VerovioError("Verovio's library is not installed: " *
        "run `import Pkg; Pkg.instantiate()`"))
    artifact_path(hash)
end

function open_library()
    lock(GLOBAL_LOCK) do
        LIBRARY[] == C_NULL || return
        prefix = library_prefix()
        file = library_file(prefix)
        isfile(file) || throw(VerovioError("Verovio's library is not found at $file"))
        handle = Libdl.dlopen(file)
        for name in NAMES
            FUNCTIONS[name] = Libdl.dlsym(handle, name)
        end
        PREFIX[] = prefix
        # Verovio's messages go to its log, read with verovio_log, not to the terminal
        ccall(FUNCTIONS[:enableLogToBuffer], Cvoid, (Bool,), true)
        LIBRARY[] = handle
    end
    nothing
end

@inline function cfunction(name::Symbol)
    LIBRARY[] == C_NULL && open_library()
    FUNCTIONS[name]
end

default_resources() = (open_library(); joinpath(PREFIX[], "share", "verovio"))

# Verovio keeps the string it returns in the toolkit and overwrites it at the next call,
# so it is copied at once.
string_from(pointer::Ptr{UInt8}) = pointer == C_NULL ? "" : unsafe_string(pointer)

json_from(text::AbstractString) = isempty(text) ? nothing : JSON.parse(text)

function options_json(options)
    isempty(options) && return "{}"
    JSON.json(Dict(String(key) => value for (key, value) in pairs(options)))
end

as_json(text::AbstractString) = String(text)
as_json(value) = JSON.json(value)

"""
    enable_log(on::Bool)

Let Verovio write its messages (errors, warnings) or keep it silent. The setting holds for
every toolkit.
"""
function enable_log(on::Bool)
    ccall(cfunction(:enableLog), Cvoid, (Bool,), on)
    nothing
end

"""
    enable_log_to_buffer(on::Bool)

Send Verovio's messages to its log, read with [`verovio_log`](@ref), when `on`, or to the
terminal. Verovio.jl sends them to the log when it opens the library. The setting holds for
every toolkit.
"""
function enable_log_to_buffer(on::Bool)
    ccall(cfunction(:enableLogToBuffer), Cvoid, (Bool,), on)
    nothing
end

# ------------------------------------------------------------------------------------------
# The toolkit
# ------------------------------------------------------------------------------------------

"""
    Toolkit(; resources = <Verovio's share/verovio>, options...)

A Verovio toolkit: it holds one loaded score, its layout and its options. Give `resources`,
the folder of Verovio's fonts and data, to use another one, or `resources = nothing` for a
toolkit without them, which can read, convert and validate but cannot draw. Further keywords
are Verovio's options, as in [`set_options!`](@ref).

A toolkit is used by one task at a time: Verovio.jl takes a lock for each call. It is freed
by the garbage collector, or at once with `close(tk)`.

```julia
tk = Toolkit(pageWidth = 2100, scale = 40)
```
"""
mutable struct Toolkit
    pointer::Ptr{Cvoid}
    lock::ReentrantLock

    function Toolkit(; resources::Union{AbstractString,Nothing} = default_resources(),
        options...)
        open_library()
        if resources !== nothing && !isdir(resources)
            throw(VerovioError("the folder of Verovio's resources is not found: $resources"))
        end
        pointer = lock(GLOBAL_LOCK) do
            if resources === nothing
                ccall(cfunction(:vrvToolkit_constructorNoResource), Ptr{Cvoid}, ())
            else
                ccall(cfunction(:vrvToolkit_constructorResourcePath), Ptr{Cvoid}, (Cstring,),
                    resources)
            end
        end
        pointer == C_NULL && throw(VerovioError("Verovio could not make a toolkit"))
        tk = finalizer(free!, new(pointer, ReentrantLock()))
        isempty(options) || set_options!(tk; options...)
        tk
    end
end

# The finalizer: it takes no lock, as finalizers may not wait.
function free!(tk::Toolkit)
    if tk.pointer != C_NULL
        ccall(FUNCTIONS[:vrvToolkit_destructor], Cvoid, (Ptr{Cvoid},), tk.pointer)
        tk.pointer = C_NULL
    end
    nothing
end

"""
    close(tk::Toolkit)

Free the toolkit and the score it holds at once, instead of waiting for the garbage
collector. A closed toolkit cannot be used again.
"""
Base.close(tk::Toolkit) = lock(() -> free!(tk), tk.lock)

Base.isopen(tk::Toolkit) = tk.pointer != C_NULL

function Base.show(io::IO, tk::Toolkit)
    print(io, "Verovio.Toolkit(", isopen(tk) ? "open" : "closed", ")")
end

# Runs f with the toolkit's pointer, holding its lock and keeping it from the collector.
function call(f, tk::Toolkit)
    lock(tk.lock) do
        tk.pointer == C_NULL && throw(VerovioError("the toolkit is closed"))
        GC.@preserve tk f(tk.pointer)
    end
end

function check(ok::Bool, tk::Toolkit, what::AbstractString)
    ok && return nothing
    log = strip(verovio_log(tk))
    throw(VerovioError(isempty(log) ? what : string(what, ": ", log)))
end

"""
    version(tk::Toolkit = Toolkit(resources = nothing))

Verovio's version, as Verovio writes it, such as `"6.4.1-fbe8f46"`.
"""
version(tk::Toolkit) = call(p -> string_from(ccall(cfunction(:vrvToolkit_getVersion),
    Ptr{UInt8}, (Ptr{Cvoid},), p)), tk)
version() = version(Toolkit(resources = nothing))

"""
    toolkit_id(tk::Toolkit)

The identifier Verovio gives the toolkit.
"""
toolkit_id(tk::Toolkit) = call(p -> string_from(ccall(cfunction(:vrvToolkit_getID),
    Ptr{UInt8}, (Ptr{Cvoid},), p)), tk)

"""
    verovio_log(tk::Toolkit)

The messages Verovio wrote at the last call that loads or draws, such as the reasons a file
could not be read.
"""
verovio_log(tk::Toolkit) = call(p -> string_from(ccall(cfunction(:vrvToolkit_getLog),
    Ptr{UInt8}, (Ptr{Cvoid},), p)), tk)

# ------------------------------------------------------------------------------------------
# Loading
# ------------------------------------------------------------------------------------------

"""
    load_data!(tk::Toolkit, data::AbstractString)

Load a score from its text: MEI, MusicXML, Humdrum, ABC, Plaine & Easie, CMME, Volpiano or
another encoding Verovio reads, found from the text unless set with
[`set_input_from!`](@ref). The score is laid out with the toolkit's options. Throws a
[`VerovioError`](@ref) with Verovio's log if it cannot be read.
"""
function load_data!(tk::Toolkit, data::AbstractString)
    ok = call(p -> ccall(cfunction(:vrvToolkit_loadData), Bool, (Ptr{Cvoid}, Cstring), p,
        data), tk)
    check(ok, tk, "Verovio could not load the data")
    tk
end

"""
    load_file!(tk::Toolkit, path::AbstractString)

Load a score from a file, compressed MusicXML (`.mxl`) included, as [`load_data!`](@ref)
does from text.
"""
function load_file!(tk::Toolkit, path::AbstractString)
    isfile(path) || throw(VerovioError("the file is not found: $path"))
    ok = call(p -> ccall(cfunction(:vrvToolkit_loadFile), Bool, (Ptr{Cvoid}, Cstring), p,
        path), tk)
    check(ok, tk, "Verovio could not load $path")
    tk
end

"""
    load_zip!(tk::Toolkit, bytes::AbstractVector{UInt8})

Load compressed MusicXML (the bytes of an `.mxl` file).
"""
function load_zip!(tk::Toolkit, bytes::AbstractVector{UInt8})
    data = Vector{UInt8}(bytes)
    ok = call(p -> ccall(cfunction(:vrvToolkit_loadZipDataBuffer), Bool,
        (Ptr{Cvoid}, Ptr{UInt8}, Cint), p, data, length(data)), tk)
    check(ok, tk, "Verovio could not load the compressed MusicXML")
    tk
end

"""
    set_input_from!(tk::Toolkit, format::AbstractString)

Read the next data in `format` instead of finding it from the text: `"mei"`, `"musicxml"`
(or `"xml"`), `"humdrum"` (or `"hum"`), `"abc"`, `"pae"`, `"volpiano"`, `"cmme.xml"`,
`"esac"` or `"gabc"`.
"""
function set_input_from!(tk::Toolkit, format::AbstractString)
    ok = call(p -> ccall(cfunction(:vrvToolkit_setInputFrom), Bool, (Ptr{Cvoid}, Cstring), p,
        format), tk)
    check(ok, tk, "Verovio does not read \"$format\"")
    tk
end

"""
    set_output_to!(tk::Toolkit, format::AbstractString)

Set the format Verovio writes to: `"mei"`, `"humdrum"` (or `"hum"`), `"pae"`, `"midi"`,
`"hummidi"`, `"timemap"` or `"expansionmap"`; it matters to Verovio's own handling of some
encodings, such as Humdrum.
"""
function set_output_to!(tk::Toolkit, format::AbstractString)
    ok = call(p -> ccall(cfunction(:vrvToolkit_setOutputTo), Bool, (Ptr{Cvoid}, Cstring), p,
        format), tk)
    check(ok, tk, "Verovio does not write \"$format\"")
    tk
end

# ------------------------------------------------------------------------------------------
# Drawing
# ------------------------------------------------------------------------------------------

"""
    page_count(tk::Toolkit)

The number of pages of the loaded score, laid out with the toolkit's options.
"""
page_count(tk::Toolkit) = call(p -> Int(ccall(cfunction(:vrvToolkit_getPageCount), Cint,
    (Ptr{Cvoid},), p)), tk)

"""
    render_svg(tk::Toolkit, page::Integer = 1; xml_declaration = false)

The SVG of one page of the loaded score, pages counted from 1. Each element of the score
keeps its identifier in the SVG.
"""
function render_svg(tk::Toolkit, page::Integer = 1; xml_declaration::Bool = false)
    count = page_count(tk)
    1 <= page <= count || throw(VerovioError("page $page is not in 1:$count"))
    call(p -> string_from(ccall(cfunction(:vrvToolkit_renderToSVG), Ptr{UInt8},
        (Ptr{Cvoid}, Cint, Bool), p, page, xml_declaration)), tk)
end

"""
    save_svg(tk::Toolkit, path::AbstractString, page::Integer = 1)

Write the SVG of one page to a file.
"""
function save_svg(tk::Toolkit, path::AbstractString, page::Integer = 1)
    ok = call(p -> ccall(cfunction(:vrvToolkit_renderToSVGFile), Bool,
        (Ptr{Cvoid}, Cstring, Cint), p, path, page), tk)
    check(ok, tk, "Verovio could not write page $page to $path")
    path
end

"""
    render_data(tk::Toolkit, data::AbstractString; options...)

Load a score from its text and return the SVG of its first page, in one call, with
Verovio's options given as keywords.
"""
function render_data(tk::Toolkit, data::AbstractString; options...)
    svg = call(p -> string_from(ccall(cfunction(:vrvToolkit_renderData), Ptr{UInt8},
        (Ptr{Cvoid}, Cstring, Cstring), p, data, options_json(options))), tk)
    check(!isempty(svg), tk, "Verovio could not draw the data")
    svg
end

# ------------------------------------------------------------------------------------------
# Writing other encodings
# ------------------------------------------------------------------------------------------

"""
    render_mei(tk::Toolkit; options...)

The loaded score in MEI. Verovio's keywords include `pageNo` (one page only), `scoreBased`
(score-based MEI, the default, or page-based), `basic` (MEI Basic), `removeIds` and
`firstMeasure`/`lastMeasure`.
"""
render_mei(tk::Toolkit; options...) = call(p -> string_from(ccall(cfunction(:vrvToolkit_getMEI),
    Ptr{UInt8}, (Ptr{Cvoid}, Cstring), p, options_json(options))), tk)

"""
    save_file(tk::Toolkit, path::AbstractString; options...)

Write the loaded score in MEI to a file, with the keywords of [`render_mei`](@ref).
"""
function save_file(tk::Toolkit, path::AbstractString; options...)
    ok = call(p -> ccall(cfunction(:vrvToolkit_saveFile), Bool, (Ptr{Cvoid}, Cstring, Cstring),
        p, path, options_json(options)), tk)
    check(ok, tk, "Verovio could not write MEI to $path")
    path
end

"""
    render_humdrum(tk::Toolkit)

The loaded score in Humdrum (`**kern`).
"""
render_humdrum(tk::Toolkit) = call(p -> string_from(ccall(cfunction(:vrvToolkit_getHumdrum),
    Ptr{UInt8}, (Ptr{Cvoid},), p)), tk)

"""
    save_humdrum(tk::Toolkit, path::AbstractString)

Write the loaded score in Humdrum to a file.
"""
function save_humdrum(tk::Toolkit, path::AbstractString)
    ok = call(p -> ccall(cfunction(:vrvToolkit_getHumdrumFile), Bool, (Ptr{Cvoid}, Cstring), p,
        path), tk)
    check(ok, tk, "Verovio could not write Humdrum to $path")
    path
end

"""
    render_pae(tk::Toolkit)

The loaded score in Plaine & Easie, the encoding of RISM's incipits.
"""
render_pae(tk::Toolkit) = call(p -> string_from(ccall(cfunction(:vrvToolkit_renderToPAE),
    Ptr{UInt8}, (Ptr{Cvoid},), p)), tk)

"""
    save_pae(tk::Toolkit, path::AbstractString)

Write the loaded score in Plaine & Easie to a file.
"""
function save_pae(tk::Toolkit, path::AbstractString)
    ok = call(p -> ccall(cfunction(:vrvToolkit_renderToPAEFile), Bool, (Ptr{Cvoid}, Cstring),
        p, path), tk)
    check(ok, tk, "Verovio could not write Plaine & Easie to $path")
    path
end

"""
    render_midi(tk::Toolkit)

The loaded score as a Standard MIDI File, in bytes.
"""
function render_midi(tk::Toolkit)
    text = call(p -> string_from(ccall(cfunction(:vrvToolkit_renderToMIDI), Ptr{UInt8},
        (Ptr{Cvoid},), p)), tk)
    check(!isempty(text), tk, "Verovio could not write MIDI")
    base64decode(text)
end

"""
    save_midi(tk::Toolkit, path::AbstractString)

Write the loaded score to a Standard MIDI File.
"""
function save_midi(tk::Toolkit, path::AbstractString)
    ok = call(p -> ccall(cfunction(:vrvToolkit_renderToMIDIFile), Bool, (Ptr{Cvoid}, Cstring),
        p, path), tk)
    check(ok, tk, "Verovio could not write MIDI to $path")
    path
end

"""
    render_timemap(tk::Toolkit; options...)

The timemap of the loaded score: one entry for each moment something starts or stops, with
its time in milliseconds (`tstamp`), its time in score time (`qstamp`, in crotchets), and the
identifiers of the elements that start (`on`) and stop (`off`). Keywords include
`includeMeasures` and `includeRests`.
"""
render_timemap(tk::Toolkit; options...) = json_from(call(p -> string_from(ccall(
    cfunction(:vrvToolkit_renderToTimemap), Ptr{UInt8}, (Ptr{Cvoid}, Cstring), p,
    options_json(options))), tk))

"""
    save_timemap(tk::Toolkit, path::AbstractString; options...)

Write the timemap of the loaded score to a JSON file.
"""
function save_timemap(tk::Toolkit, path::AbstractString; options...)
    ok = call(p -> ccall(cfunction(:vrvToolkit_renderToTimemapFile), Bool,
        (Ptr{Cvoid}, Cstring, Cstring), p, path, options_json(options)), tk)
    check(ok, tk, "Verovio could not write the timemap to $path")
    path
end

"""
    render_expansion_map(tk::Toolkit)

The expansion map of the loaded score: for each element, the identifiers of its copies when
repeats are written out (an MEI `expansion`).
"""
render_expansion_map(tk::Toolkit) = json_from(call(p -> string_from(ccall(
    cfunction(:vrvToolkit_renderToExpansionMap), Ptr{UInt8}, (Ptr{Cvoid},), p)), tk))

"""
    save_expansion_map(tk::Toolkit, path::AbstractString)

Write the expansion map of the loaded score to a JSON file.
"""
function save_expansion_map(tk::Toolkit, path::AbstractString)
    ok = call(p -> ccall(cfunction(:vrvToolkit_renderToExpansionMapFile), Bool,
        (Ptr{Cvoid}, Cstring), p, path), tk)
    check(ok, tk, "Verovio could not write the expansion map to $path")
    path
end

"""
    convert_humdrum_to_humdrum(tk::Toolkit, data::AbstractString)

Humdrum data passed through Verovio's Humdrum filters (those named in the data's `!!!filter`
lines), as Humdrum.
"""
convert_humdrum_to_humdrum(tk::Toolkit, data::AbstractString) = call(p -> string_from(ccall(
    cfunction(:vrvToolkit_convertHumdrumToHumdrum), Ptr{UInt8}, (Ptr{Cvoid}, Cstring), p,
    data)), tk)

"""
    convert_humdrum_to_midi(tk::Toolkit, data::AbstractString)

Humdrum data as a Standard MIDI File, in bytes, without laying out a score.
"""
function convert_humdrum_to_midi(tk::Toolkit, data::AbstractString)
    text = call(p -> string_from(ccall(cfunction(:vrvToolkit_convertHumdrumToMIDI), Ptr{UInt8},
        (Ptr{Cvoid}, Cstring), p, data)), tk)
    check(!isempty(text), tk, "Verovio could not convert the Humdrum data to MIDI")
    base64decode(text)
end

"""
    convert_mei_to_humdrum(tk::Toolkit, data::AbstractString)

MEI data as Humdrum, without laying out a score.
"""
convert_mei_to_humdrum(tk::Toolkit, data::AbstractString) = call(p -> string_from(ccall(
    cfunction(:vrvToolkit_convertMEIToHumdrum), Ptr{UInt8}, (Ptr{Cvoid}, Cstring), p, data)),
    tk)

"""
    validate_pae(tk::Toolkit, data::AbstractString)

Check Plaine & Easie data, in its `@` form or as JSON, and return Verovio's findings: empty
when it found nothing wrong, otherwise each message with the place it refers to.
"""
validate_pae(tk::Toolkit, data::AbstractString) = json_from(call(p -> string_from(ccall(
    cfunction(:vrvToolkit_validatePAE), Ptr{UInt8}, (Ptr{Cvoid}, Cstring), p, data)), tk))

"""
    validate_pae_file(tk::Toolkit, path::AbstractString)

Check a file of Plaine & Easie data, as [`validate_pae`](@ref) does.
"""
function validate_pae_file(tk::Toolkit, path::AbstractString)
    isfile(path) || throw(VerovioError("the file is not found: $path"))
    json_from(call(p -> string_from(ccall(cfunction(:vrvToolkit_validatePAEFile), Ptr{UInt8},
        (Ptr{Cvoid}, Cstring), p, path)), tk))
end

# ------------------------------------------------------------------------------------------
# Options and layout
# ------------------------------------------------------------------------------------------

"""
    options(tk::Toolkit)

The toolkit's options and their values, by Verovio's names (such as `"pageWidth"`,
`"scale"`, `"breaks"`, `"font"`).
"""
options(tk::Toolkit) = json_from(call(p -> string_from(ccall(cfunction(:vrvToolkit_getOptions),
    Ptr{UInt8}, (Ptr{Cvoid},), p)), tk))

"""
    default_options(tk::Toolkit)

Verovio's options with their default values.
"""
default_options(tk::Toolkit) = json_from(call(p -> string_from(ccall(
    cfunction(:vrvToolkit_getDefaultOptions), Ptr{UInt8}, (Ptr{Cvoid},), p)), tk))

"""
    available_options(tk::Toolkit)

Every option Verovio has, in groups, with its type, default, range and description.
"""
available_options(tk::Toolkit) = json_from(call(p -> string_from(ccall(
    cfunction(:vrvToolkit_getAvailableOptions), Ptr{UInt8}, (Ptr{Cvoid},), p)), tk))

"""
    option_usage(tk::Toolkit)

The description of every option, as Verovio's command line prints it.
"""
option_usage(tk::Toolkit) = call(p -> string_from(ccall(
    cfunction(:vrvToolkit_getOptionUsageString), Ptr{UInt8}, (Ptr{Cvoid},), p)), tk)

"""
    set_options!(tk::Toolkit; options...)
    set_options!(tk::Toolkit, options::AbstractDict)

Set Verovio's options, by Verovio's names: for example
`set_options!(tk; pageWidth = 2100, scale = 40, breaks = "none", font = "Leipzig")`.
They apply to the next score loaded; [`redo_layout!`](@ref) applies them to the loaded one.
Verovio skips a value it cannot convert, such as `pageWidth = "wide"`, keeps the option as
it was, and says so in [`verovio_log`](@ref).
"""
function set_options!(tk::Toolkit; options...)
    ok = call(p -> ccall(cfunction(:vrvToolkit_setOptions), Bool, (Ptr{Cvoid}, Cstring), p,
        options_json(options)), tk)
    check(ok, tk, "Verovio did not accept the options")
    tk
end

set_options!(tk::Toolkit, options::AbstractDict) =
    set_options!(tk; (Symbol(key) => value for (key, value) in options)...)

"""
    reset_options!(tk::Toolkit)

Give every option its default value again.
"""
function reset_options!(tk::Toolkit)
    call(p -> ccall(cfunction(:vrvToolkit_resetOptions), Cvoid, (Ptr{Cvoid},), p), tk)
    tk
end

"""
    scale(tk::Toolkit)

The scale of the drawing, in per cent.
"""
scale(tk::Toolkit) = call(p -> Int(ccall(cfunction(:vrvToolkit_getScale), Cint, (Ptr{Cvoid},),
    p)), tk)

"""
    set_scale!(tk::Toolkit, percent::Integer)

Set the scale of the drawing, in per cent.
"""
function set_scale!(tk::Toolkit, percent::Integer)
    ok = call(p -> ccall(cfunction(:vrvToolkit_setScale), Bool, (Ptr{Cvoid}, Cint), p,
        percent), tk)
    check(ok, tk, "Verovio did not accept the scale $percent")
    tk
end

"""
    resource_path(tk::Toolkit)

The folder of the fonts and data the toolkit uses.
"""
resource_path(tk::Toolkit) = call(p -> string_from(ccall(cfunction(:vrvToolkit_getResourcePath),
    Ptr{UInt8}, (Ptr{Cvoid},), p)), tk)

"""
    set_resource_path!(tk::Toolkit, path::AbstractString)

Use the fonts and data in another folder.
"""
function set_resource_path!(tk::Toolkit, path::AbstractString)
    ok = call(p -> ccall(cfunction(:vrvToolkit_setResourcePath), Bool, (Ptr{Cvoid}, Cstring),
        p, path), tk)
    check(ok, tk, "Verovio could not use the resources in $path")
    tk
end

"""
    reset_xml_id_seed!(tk::Toolkit, seed::Integer)

Start the identifiers Verovio makes for elements without one from `seed`, so that the same
score gets the same identifiers each time.
"""
function reset_xml_id_seed!(tk::Toolkit, seed::Integer)
    call(p -> ccall(cfunction(:vrvToolkit_resetXmlIdSeed), Cvoid, (Ptr{Cvoid}, Cint), p, seed),
        tk)
    tk
end

"""
    redo_layout!(tk::Toolkit; options...)

Lay out the loaded score again, after options changed; `resetCache = false` keeps the
horizontal layout and redoes only the pages.
"""
function redo_layout!(tk::Toolkit; options...)
    call(p -> ccall(cfunction(:vrvToolkit_redoLayout), Cvoid, (Ptr{Cvoid}, Cstring), p,
        options_json(options)), tk)
    tk
end

"""
    redo_pitch_positions!(tk::Toolkit)

Place the notes of the current page again from their pitches, after an edit, without laying
out the page anew.
"""
function redo_pitch_positions!(tk::Toolkit)
    call(p -> ccall(cfunction(:vrvToolkit_redoPagePitchPosLayout), Cvoid, (Ptr{Cvoid},), p), tk)
    tk
end

"""
    select!(tk::Toolkit; selection...)
    select!(tk::Toolkit, selection)

Keep part of the loaded score, such as `select!(tk; measureRange = "2-4")`, or everything
again with `select!(tk, Dict())`. Call [`redo_layout!`](@ref) after it.
"""
function select!(tk::Toolkit, selection)
    ok = call(p -> ccall(cfunction(:vrvToolkit_select), Bool, (Ptr{Cvoid}, Cstring), p,
        as_json(selection)), tk)
    check(ok, tk, "Verovio did not accept the selection")
    tk
end

select!(tk::Toolkit; selection...) = select!(tk, options_json(selection))

# ------------------------------------------------------------------------------------------
# Elements and time
# ------------------------------------------------------------------------------------------

"""
    page_with_element(tk::Toolkit, id::AbstractString)

The page the element is on, counted from 1, or 0 when there is no such element.
"""
page_with_element(tk::Toolkit, id::AbstractString) = call(p -> Int(ccall(
    cfunction(:vrvToolkit_getPageWithElement), Cint, (Ptr{Cvoid}, Cstring), p, id)), tk)

"""
    time_for_element(tk::Toolkit, id::AbstractString)

The time, in milliseconds, at which the element starts when the score is played.
"""
time_for_element(tk::Toolkit, id::AbstractString) = call(p -> ccall(
    cfunction(:vrvToolkit_getTimeForElement), Cdouble, (Ptr{Cvoid}, Cstring), p, id), tk)

"""
    times_for_element(tk::Toolkit, id::AbstractString)

The times of an element in score time and in real time: its onsets and offsets in crotchets
(`qfracOn`, `qfracOff`, `qfracDuration`, each a numerator and a denominator) and in
milliseconds (`tstampOn`, `tstampOff`), one of each for every time it is played.

In Verovio 6.4.1 every time is 0 unless the toolkit was made with `expandNever = true`:
Verovio finds the element in the drawn score but computes the times on the copy it makes
for MIDI. [`time_for_element`](@ref) and [`midi_values_for_element`](@ref) give the right
times either way.
"""
times_for_element(tk::Toolkit, id::AbstractString) = json_from(call(p -> string_from(ccall(
    cfunction(:vrvToolkit_getTimesForElement), Ptr{UInt8}, (Ptr{Cvoid}, Cstring), p, id)), tk))

"""
    elements_at_time(tk::Toolkit, milliseconds::Integer)

The elements sounding at a time: the identifiers of the `notes`, `chords` and `rests`, the
`page` and the `measure` (bar).
"""
elements_at_time(tk::Toolkit, milliseconds::Integer) = json_from(call(p -> string_from(ccall(
    cfunction(:vrvToolkit_getElementsAtTime), Ptr{UInt8}, (Ptr{Cvoid}, Cint), p,
    milliseconds)), tk))

"""
    element_attributes(tk::Toolkit, id::AbstractString)

The MEI attributes of an element, such as `pname`, `oct` and `dur` for a note.
"""
element_attributes(tk::Toolkit, id::AbstractString) = json_from(call(p -> string_from(ccall(
    cfunction(:vrvToolkit_getElementAttr), Ptr{UInt8}, (Ptr{Cvoid}, Cstring), p, id)), tk))

"""
    midi_values_for_element(tk::Toolkit, id::AbstractString)

A note's MIDI `pitch`, its `time` and its `duration` in milliseconds.
"""
midi_values_for_element(tk::Toolkit, id::AbstractString) = json_from(call(p -> string_from(ccall(
    cfunction(:vrvToolkit_getMIDIValuesForElement), Ptr{UInt8}, (Ptr{Cvoid}, Cstring), p,
    id)), tk))

"""
    expansion_ids_for_element(tk::Toolkit, id::AbstractString)

The identifiers of an element and of its copies when repeats are written out.
"""
expansion_ids_for_element(tk::Toolkit, id::AbstractString) = json_from(call(p -> string_from(
    ccall(cfunction(:vrvToolkit_getExpansionIdsForElement), Ptr{UInt8}, (Ptr{Cvoid}, Cstring),
    p, id)), tk))

"""
    notated_id_for_element(tk::Toolkit, id::AbstractString)

The identifier of the notated element a copy made by an expansion comes from.
"""
notated_id_for_element(tk::Toolkit, id::AbstractString) = call(p -> string_from(ccall(
    cfunction(:vrvToolkit_getNotatedIdForElement), Ptr{UInt8}, (Ptr{Cvoid}, Cstring), p, id)),
    tk)

"""
    descriptive_features(tk::Toolkit; options...)

The melodic features of the loaded score that a melody search compares: its pitches
(`pitchesChromatic`, `pitchesDiatonic`, `pitchesChromaticWithDuration`, with `pitchesIds`),
its intervals (`intervalsChromatic`, `intervalsDiatonic`) and its contour
(`intervalGrossContour`, `intervalRefinedContour`).
"""
descriptive_features(tk::Toolkit; options...) = json_from(call(p -> string_from(ccall(
    cfunction(:vrvToolkit_getDescriptiveFeatures), Ptr{UInt8}, (Ptr{Cvoid}, Cstring), p,
    options_json(options))), tk))

# ------------------------------------------------------------------------------------------
# Editing
# ------------------------------------------------------------------------------------------

"""
    edit!(tk::Toolkit, action)

Run an action of Verovio's editor on the loaded score: `action` is a dictionary, or its
JSON, with the `action` and its `param`. Returns whether Verovio did it; its answer is read
with [`edit_response`](@ref) and [`edit_status`](@ref).
"""
edit!(tk::Toolkit, action) = call(p -> ccall(cfunction(:vrvToolkit_edit), Bool,
    (Ptr{Cvoid}, Cstring), p, as_json(action)), tk)

"""
    edit_response(tk::Toolkit)

Verovio's answer to the last editor action.
"""
edit_response(tk::Toolkit) = call(p -> string_from(ccall(cfunction(:vrvToolkit_editResponse),
    Ptr{UInt8}, (Ptr{Cvoid},), p)), tk)

"""
    edit_status(tk::Toolkit)

The state of Verovio's editor after the last action.
"""
edit_status(tk::Toolkit) = call(p -> string_from(ccall(cfunction(:vrvToolkit_editStatus),
    Ptr{UInt8}, (Ptr{Cvoid},), p)), tk)

end # module
