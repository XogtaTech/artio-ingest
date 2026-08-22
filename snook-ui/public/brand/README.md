Drop the logo here as `snook-logo.png`.

The rail shows it the moment it exists and falls back to the drawn mark in
`src/brand/SnookMark.tsx` when it does not, so a checkout without the artwork
still has a logo rather than a broken image.

Two things the file has to survive, because the rail is 224px wide and the app
has a dark theme:

- it renders at 26px tall, so a full lockup with the wordmark will not read —
  crop to the mark, or raise the height in `App.tsx`
- black ink disappears on `#111113`; the blue mark works on both grounds
