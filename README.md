<!-- README.md -->
# Keepnear P2P test (trial)

Can two PCs in different homes reach each other directly, with no port open in
either router? Open it on both, copy the code of one, press Enter in the other.
Built on [Iroh](https://github.com/n0-computer/iroh) (MIT / Apache-2.0).

- Iroh's public servers introduce the two PCs. Test data (generated, at most
  about 80 MB a run) is sent only while the connection is direct.
- Reads no files. Writes one report next to itself. Changes nothing else.
- Not part of Keepnear or its network helper.
