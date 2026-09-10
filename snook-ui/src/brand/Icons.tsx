/** The two rail toggles, drawn rather than spelled.
 *
 * Moon and sun are the settled pair for this and need no caption. They now
 * show what is *currently* true rather than what a press will do, because the
 * theme control cycles through three states and an icon naming the next one
 * leaves you unable to tell where you are. The words survive as the accessible
 * name and as a tooltip, and they say both: what is set, and what a press does.
 *
 * Drawn as SVG on currentColor rather than set as emoji: a glyph renders as
 * whatever font the machine has, in whatever colour that font decided, and
 * these have to sit at one weight beside four nav icons in two themes.
 */
const box = {
  width: 16, height: 16, viewBox: "0 0 16 16", fill: "none",
  stroke: "currentColor", strokeWidth: 1.4,
  strokeLinecap: "round" as const, strokeLinejoin: "round" as const,
  "aria-hidden": true,
};

/** Shown while the page is light: pressing it goes dark. */
export const MoonIcon = () => (
  <svg {...box}>
    <path d="M13.5 9.6A5.8 5.8 0 0 1 6.4 2.5a5.8 5.8 0 1 0 7.1 7.1Z" />
  </svg>
);

/** Shown while the page is dark: pressing it comes back to light. */
export const SunIcon = () => (
  <svg {...box}>
    <circle cx="8" cy="8" r="3.1" />
    <path d="M8 1v1.6M8 13.4V15M15 8h-1.6M2.6 8H1M12.9 3.1l-1.1 1.1M4.2 11.8l-1.1 1.1M12.9 12.9l-1.1-1.1M4.2 4.2 3.1 3.1" />
  </svg>
);

/** Following the system: a disc half in each theme, the shape every platform
 *  uses for "auto". Not a monitor glyph — the choice is about appearance, and
 *  at 16px a monitor is a rectangle with a foot. */
export const AutoIcon = () => (
  <svg {...box}>
    <circle cx="8" cy="8" r="6.4" />
    <path d="M8 1.6a6.4 6.4 0 0 1 0 12.8Z" fill="currentColor" stroke="none" />
  </svg>
);

/** Field notes: the information mark, for the explanations under fields. */
export const InfoIcon = () => (
  <svg {...box}>
    <circle cx="8" cy="8" r="6.4" />
    <path d="M8 7.2v4" />
    <path d="M8 4.8h.01" strokeWidth={1.8} />
  </svg>
);
