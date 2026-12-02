# vca2-drivers

Intel VCA2 (VCA1585LMV) host and node stack from OpenVisualCloud/VCAC-SW, ported to Ubuntu 22.04 (Linux 5.15).

- **`agent_install.md`**: point an AI agent with a shell on the host at this file and it does the full bring-up, with safety rules and stop points.
- `docs/BRINGUP.md`: the same steps written for a person.
- `docs/PORTING_MATRIX.md`: what was changed and why, and what has been tested.
- `tools/vca-bringup.sh`: preflight, build, install, staged load, rollback.
- `tools/build-node-image.sh`: builds a bootable Ubuntu 22.04 image for the three Xeon nodes.
- `UPSTREAM`: the imported upstream revision.
