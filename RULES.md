# Rules

## Language

- Everything in the repository is written in English: code, comments, commit messages and Markdown files.

## Coding style

- Follow the style already used in the repository. When editing a file, match that file.
- Keep code and comments to the minimum needed. A comment explains why, not what.
- Do not restyle or reformat code that is not part of the change.

## Repository layout

- `src/rtl/controller/` holds only the validated controller microarchitecture. `HBM_controller_top.sv` is the module to instantiate from outside.
- `src/rtl/boards/<board>/` holds the board top modules and the board constraints.
- `ips/` holds the Tcl scripts that generate the Xilinx IPs.
- `scripts/` holds every other script.
