# Altboard + TinyASR (Persian)

Overlay patch on [Altboard](https://github.com/Altboard/Altboard) (pinned commit
`63675f129b0f34f1f8c742ea389f14500d2096b4`) adding a TinyASR engine with the
Shenava Rizeh v1.6 Persian model, built unsigned via GitHub Actions.

The workflow clones upstream Altboard, applies these files, builds the TinyASR
static library, and uploads `Altboard-TinyASR.ipa` as an artifact. Sign and
install it with your own Apple ID.

Altboard and TinyASR are GPL-3.0; this overlay is GPL-3.0 as well.
