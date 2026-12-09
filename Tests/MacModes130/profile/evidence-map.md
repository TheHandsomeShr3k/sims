# Mac 1.130 offline profile adapter evidence

Pinned original ARM64 Main: `TheSims4-1.130.analysis.macho`, SHA-256 `207e352646e459c6b0b32e5215e750e09df7786f6ad9283fe96392718efb0caa`. All offsets below are relative to its `0x100000000` image base. The adapter verifies the source UUID (`7eb25478-eef2-3a1d-9469-bfa4a6cb3176`) and exact runtime bytes before installing.

| Fact | Offset | Evidence / guard |
| --- | ---: | --- |
| Offline selector | `0x12642b0` | Original `80000037`; expected patched NOP `1f2003d5`. |
| Offline EA initializer | `0x12d44a8` | Original `ff8303d1f85f0aa9f6570ba9`; expected local three-instruction replacement `1fa800b920008052c0035fd6`. |
| Singleton construction boundary | `0x12d1dec` | `mov x0,x19; bl 0x22ef140; b ...`; guard-release return PC `0x12d1df4`. |
| Guard and service object | `0x29fa230`, `0x29fa2f8` | `adrp/add x19` before acquire; constructor operates on `guard + 0xc8`. SDK state is at service `+0xa8`. |
| Vtable address point | `0x28ee000` | ABI header at `0x28edff0`, RTTI pointer at `0x28edff8`; 52 function entries. |
| Initializer slot | `0x28ee070` | Entry 14 points to `0x12d44a8`. |
| Persona-name getters | `0x12db530`, `0x12db588` | Entries 0 and 7 share the same 12-byte prefix; only these two slots are replaced in the immutable shadow. |
| Native name input | `0x255ff29` | `CSM_PersonaName` string referenced twice by `0x12d10b4` at `0x12d110c` and `0x12d1140` (`persona-static-refs.json`). |

The constructor calls the existing Main `__cxa_guard_release` stub at `0x22ef140`. `SimsMacLocal.m` resolves that import with an isolated C++ guard and verifies GOT slot `0x299d230` points to `sm_guard_bridge`; the profile path then distinguishes its exact guard and return PC. The normal guard release still forwards to libc++abi. Online mode never stages a local name, so its original persona getters remain in use.

`SCDLCCatalogMac.inc` now accepts optional `display_name` only in `offline-local` markers, using the same `SCProfileNameValidation.inc` function as the profile loader. Other marker keys and the pack-root restriction remain unchanged. The marker is checked before `sc_dlc_bundle` is published; its former rejection of `display_name` blocked catalog setup and later profile loading in the initial live test.

Run `python3 Tests/MacModes130/profile/run_tests.py /path/to/TheSims4-1.130.analysis.macho` with the separately retained analysis image. The runner verifies its pinned SHA-256, compiles the profile harness with ASan/UBSan, and covers 13 cases. The harness executes the real `sc_dlc_setup_paths_for_bundle` and marker parser, including old and new offline markers, online without a name, invalid and unknown fields, and a wrong pack root. It simulates the published Main memory; it does not execute the game.
