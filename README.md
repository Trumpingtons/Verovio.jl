# Verovio.jl

Julia interface to [Verovio](https://www.verovio.org), the music engraving library of the RISM Digital Center. It reads MEI, MusicXML, Humdrum, ABC, Plaine & Easie, CMME and Volpiano, draws scores as SVG, and writes MEI, Plaine & Easie, MIDI and timemaps. It does not write Humdrum.

Verovio.jl covers Verovio's whole C interface: loading, drawing, conversion, options, the times and attributes of each element, melodic features for searching, Plaine & Easie validation and the editor.

## Installation

```julia
import Pkg
Pkg.add(url = "https://github.com/Trumpingtons/Verovio.jl")
```

Verovio.jl calls Verovio's shared library, which Pkg installs with it on Linux, macOS, Windows and FreeBSD. To use another build of Verovio, set `VEROVIO_PREFIX` to the folder it is installed in, with the library in `lib` (`bin` on Windows) and its fonts and data in `share/verovio`:

```julia
ENV["VEROVIO_PREFIX"] = "/path/to/verovio"
using Verovio
```

## Example

```julia
using Verovio

tk = Toolkit(pageWidth = 2100, scale = 40)
load_file!(tk, "score.mei")          # or .musicxml, .mxl, .krn, .abc
write("page1.svg", render_svg(tk, 1))

midi = render_midi(tk)               # bytes of a Standard MIDI File
time_for_element(tk, "note-12")      # when a note starts, in milliseconds
descriptive_features(tk)             # pitches, intervals and contour

set_input_from!(tk, "pae")           # a RISM incipit
load_data!(tk, "@clef:G-2\n@keysig:bB\n@timesig:3/4\n@data:'4CDE/2F4G")
render_mei(tk)
```

Each function has a docstring: `?render_svg`.

## Licence

Verovio.jl is released under the MIT licence. Verovio is released under the GNU Lesser General Public License, version 3 or later.
