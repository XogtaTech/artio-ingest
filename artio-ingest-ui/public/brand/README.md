`artio-logo.png` is the Artio mark, named for the Celtic bear goddess: a
bear protecting its cub even inside a fortress, which is what the platform
does for data already behind the walls. Cropped to the mark with a
transparent surround, 192px square. The rail shows it
(`src/brand/BrandMark.tsx` tries `/brand/artio-logo.png` first) and falls back
to the drawn mark in `src/brand/ArtioMark.tsx` if the image fails to load.

The same mark is the favicon of every Artio console and of the platform page
(`favicon.ico`, `favicon-32.png` and `apple-touch-icon.png` in `public/`).

It renders at 46px tall (`<BrandMark height={46} />` in `App.tsx`); the navy
field with the white bears reads on both the light and the dark canvas.
