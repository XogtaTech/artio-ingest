Drop the logo here as `artio-logo.png`.

The rail shows it the moment it exists (`src/brand/BrandMark.tsx` tries
`/brand/artio-logo.png` first) and falls back to the drawn mark in
`src/brand/ArtioMark.tsx` when the image fails to load, so a checkout without
the artwork still has a logo rather than a broken image. The PNG is not
committed; this directory holds only this note.

Two things the file has to survive, because the rail is 224px wide and the app
has a dark theme:

- it renders at 46px tall (`<BrandMark height={46} />` in `App.tsx`), so a
  full lockup with the wordmark will not read at that width; crop to the mark,
  or change the height there
- black ink disappears on `#111113`, the dark canvas in `tokens.css`; the blue
  mark works on both grounds
