using Verovio
using MIDI
using Test

const DATA = joinpath(@__DIR__, "data")
const MEI_SCALE = joinpath(DATA, "scale.mei")
const MUSICXML_SCALE = joinpath(DATA, "scale.musicxml")

# The C major scale of both files: two bars of crotchets at 120 crotchets a minute, so each
# note lasts 500 ms, from middle C (MIDI 60) to the C above it (MIDI 72).
const PNAMES = ["c", "d", "e", "f", "g", "a", "b", "c"]
const OCTAVES = ["4", "4", "4", "4", "4", "4", "4", "5"]
const MIDI_PITCHES = [60, 62, 64, 65, 67, 69, 71, 72]

# The pitch names and octaves of the notes of an MEI text, in order.
mei_pitches(mei) = ([m[1] for m in eachmatch(r"<note\b[^>]*\bpname=\"([a-g])\"", mei)],
    [m[1] for m in eachmatch(r"<note\b[^>]*\boct=\"(\d)\"", mei)])

# The notes of a Standard MIDI File in bytes, as (pitch, onset in crotchets).
function midi_notes(bytes)
    path = tempname() * ".mid"
    write(path, bytes)
    file = MIDI.load(path)
    rm(path)
    notes = [(Int(note.pitch), note.position / file.tpq)
             for track in file.tracks for note in getnotes(track, file.tpq)]
    sort(notes, by = last)
end

@testset "Verovio.jl" begin
    @testset "Toolkit" begin
        @test startswith(version(), "6.")
        tk = Toolkit()
        @test isopen(tk)
        @test isdir(resource_path(tk))
        @test !isempty(toolkit_id(tk))
        close(tk)
        @test !isopen(tk)
        @test_throws VerovioError page_count(tk)
        @test_throws VerovioError Toolkit(resources = joinpath(DATA, "no such folder"))
    end

    @testset "MEI" begin
        tk = Toolkit()
        load_file!(tk, MEI_SCALE)
        @test page_count(tk) == 1

        svg = render_svg(tk, 1)
        @test startswith(svg, "<svg")
        @test all(id -> occursin("id=\"$id\"", svg), ["n$i" for i in 1:8])
        @test_throws VerovioError render_svg(tk, 2)

        @test mei_pitches(render_mei(tk)) == (PNAMES, OCTAVES)
        @test page_with_element(tk, "n8") == 1
        @test page_with_element(tk, "nothing") == 0

        attributes = element_attributes(tk, "n3")
        @test attributes["pname"] == "e" && attributes["oct"] == "4"

        # Times: note k starts at (k - 1) * 500 ms
        @test [time_for_element(tk, "n$k") for k in 1:8] == [(k - 1) * 500.0 for k in 1:8]
        values = midi_values_for_element(tk, "n3")
        @test (values["pitch"], values["time"], values["duration"]) == (64, 1000, 500)
        @test elements_at_time(tk, 750)["notes"] == ["n2"]
        @test elements_at_time(tk, 2750)["measure"] == "m2"

        timemap = render_timemap(tk)
        onsets = Dict(id => entry["tstamp"] for entry in timemap for id in get(entry, "on", []))
        @test [onsets["n$k"] for k in 1:8] == [(k - 1) * 500 for k in 1:8]

        # Melodic features: the steps of a major scale, all rising
        features = descriptive_features(tk)
        @test features["intervalsChromatic"] == ["2", "2", "1", "2", "2", "2", "1"]
        @test all(==("U"), features["intervalGrossContour"])
    end

    @testset "Times of an element" begin
        tk = Toolkit(expandNever = true)
        load_file!(tk, MEI_SCALE)
        times = times_for_element(tk, "n3")
        @test times["qfracOn"] == [[2, 1]] && times["qfracOff"] == [[3, 1]]
        @test times["tstampOn"] == [1000] && times["tstampOff"] == [1500]
    end

    @testset "Other encodings from MEI" begin
        tk = Toolkit()
        load_file!(tk, MEI_SCALE)

        # Humdrum: **kern writes a crotchet middle C as 4c and the C above as 4cc
        humdrum = render_humdrum(tk)
        @test occursin("**kern", humdrum)
        kern = [first(split(line, '\t')) for line in split(humdrum, '\n')]
        tokens = filter(token -> occursin(r"^[^!*=]", token), kern)
        @test tokens == ["4c", "4d", "4e", "4f", "4g", "4a", "4b", "4cc"]
        @test occursin("**kern", convert_mei_to_humdrum(tk, read(MEI_SCALE, String)))

        # Plaine & Easie: the pitch letters of the data, with the bar line between the bars
        pae = render_pae(tk)
        data = last(split(pae, "@data:"))
        @test rstrip(replace(data, r"[^A-G/]" => ""), '/') == "CDEF/GABC"

        # MIDI
        bytes = render_midi(tk)
        @test bytes[1:4] == codeunits("MThd")
        notes = midi_notes(bytes)
        @test first.(notes) == MIDI_PITCHES
        @test last.(notes) == 0:7

        mktempdir() do folder
            @test isfile(save_file(tk, joinpath(folder, "scale.mei")))
            @test mei_pitches(read(joinpath(folder, "scale.mei"), String)) == (PNAMES, OCTAVES)
            @test read(save_midi(tk, joinpath(folder, "scale.mid"))) == bytes
            @test occursin("<svg", read(save_svg(tk, joinpath(folder, "scale.svg")), String))
            @test occursin("**kern", read(save_humdrum(tk, joinpath(folder, "scale.krn")), String))
            @test isfile(save_pae(tk, joinpath(folder, "scale.pae")))
            @test isfile(save_timemap(tk, joinpath(folder, "scale.json")))
        end
    end

    @testset "MusicXML" begin
        tk = Toolkit()
        load_file!(tk, MUSICXML_SCALE)
        @test page_count(tk) == 1
        @test startswith(render_svg(tk), "<svg")
        @test mei_pitches(render_mei(tk)) == (PNAMES, OCTAVES)
        notes = midi_notes(render_midi(tk))
        @test first.(notes) == MIDI_PITCHES
        @test last.(notes) == 0:7

        # The same text with load_data!, and in one call with render_data
        text = read(MUSICXML_SCALE, String)
        @test mei_pitches(render_mei(load_data!(Toolkit(), text))) == (PNAMES, OCTAVES)
        @test startswith(render_data(Toolkit(), text; scale = 50), "<svg")
    end

    @testset "Plaine & Easie" begin
        # F major (B flat), 3/4: crotchets C D E, then a minim F and a crotchet G
        incipit = "@clef:G-2\n@keysig:bB\n@timesig:3/4\n@data:'4CDE/2F4G"
        tk = Toolkit()
        @test isempty(validate_pae(tk, incipit))
        findings = validate_pae(tk, replace(incipit, "4G" => "4Q"))
        @test !isempty(findings)

        set_input_from!(tk, "pae")
        load_data!(tk, incipit)
        mei = render_mei(tk)
        @test mei_pitches(mei) == (["c", "d", "e", "f", "g"], ["4", "4", "4", "4", "4"])
        @test occursin("sig=\"1f\"", mei)
        @test occursin("dur=\"2\"", mei)
        @test first.(midi_notes(render_midi(tk))) == [60, 62, 64, 65, 67]

        mktempdir() do folder
            path = joinpath(folder, "incipit.pae")
            write(path, incipit)
            @test isempty(validate_pae_file(tk, path))
        end
    end

    @testset "Options" begin
        tk = Toolkit(pageWidth = 1500)
        @test options(tk)["pageWidth"] == 1500
        set_options!(tk; pageWidth = 1800, breaks = "none")
        @test options(tk)["pageWidth"] == 1800
        @test options(tk)["breaks"] == "none"
        set_options!(tk, Dict("pageHeight" => 1000))
        @test options(tk)["pageHeight"] == 1000
        reset_options!(tk)
        @test options(tk)["pageWidth"] == default_options(tk)["pageWidth"]
        @test !isempty(available_options(tk))
        @test occursin("--page-width", option_usage(tk))
        # Verovio keeps an option whose value it cannot convert
        set_options!(tk; pageWidth = 1800)
        set_options!(tk; pageWidth = "wide")
        @test options(tk)["pageWidth"] == 1800

        set_scale!(tk, 50)
        @test scale(tk) == 50
        load_file!(tk, MEI_SCALE)
        redo_layout!(tk)
        @test page_count(tk) == 1
    end

    @testset "Selection" begin
        tk = Toolkit()
        load_file!(tk, MEI_SCALE)
        select!(tk; measureRange = "2-2")
        redo_layout!(tk)
        svg = render_svg(tk)
        @test occursin("id=\"n5\"", svg) && !occursin("id=\"n1\"", svg)
    end

    @testset "Errors" begin
        tk = Toolkit()
        @test_throws VerovioError load_file!(tk, joinpath(DATA, "no such file.mei"))
        @test_throws VerovioError load_data!(tk, "<mei xmlns=\"http://www.music-encoding.org/ns/mei\"><music>")
        @test_throws VerovioError set_input_from!(tk, "no such format")
    end
end
