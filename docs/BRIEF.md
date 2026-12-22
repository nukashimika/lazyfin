# Redesign brief (project owner, verbatim requirements, condensed)

The current UI is unacceptable. This is a comprehensive UX redesign, not a cosmetic refresh.
Design authority: **designer** (owns docs/DESIGN.md; canvas implements it). Nobody else invents navigation, layouts or component styles.

lazygit, Yazi and btop are references for information architecture, spatial organisation and interaction.
(The owner's sentence is truncated; it goes on to warn about borders, decorative headings, redundant metadata, arbitrary symbols.)

Before code: a unified interaction model, screen layouts, component hierarchy and design system (docs/DESIGN.md).

## Shell
Persistent, three independently scrolling regions:
- compact sidebar: Home, Search, media libraries, Favorites, History, Settings. Never buried under content.
- primary content for the selected destination
- contextual detail panel for the selected item, where appropriate
Collapse secondary panels intelligently on small terminals.

## Screens
- Home: curated dashboard. Small selections of Continue Watching and Next Up, explicit access to the full lists.
- Browsing: recognisable titles, meaningful grouping, strong selection, readable metadata. Poster thumbnails when the
  terminal permits, with a designed text-only fallback. Do not truncate titles while space is left unused.
- Login: compact bounded form, distinct input fields, explicit actions, visible keys. Discovered servers selectable.
  Password and Quick Connect are separate states; Quick Connect shows its code prominently in a focused dialog with
  instructions and cancel. Loading, errors and connection status handled.
- Now Playing: integrated view with controls, progress, media info, audio/subtitle selection, queue. mpv stays
  (external window fine); the TUI remains a useful controller.
- Search is first-class. Every screen has intentional empty, loading and error states.

## Interaction
Consistent everywhere: arrows (+ hjkl), Tab between regions, Enter primary action, Esc back.
Compact context-sensitive keybinding bar. Focused panel, selection, active destination and disabled actions clearly distinct.

## Visual
Restrained cohesive palette, semantic colours, accessible contrast. Selection recognisable without colour.
Hierarchy by alignment, padding, attributes, spacing. No one enormous border. A native terminal app, not a website
or command output.

## Acceptance
- A first-time user can connect without guessing keys.
- Every library is immediately accessible regardless of history length.
- Focused region and selection are unmistakable.
- Home is useful without much scrolling.
- Productive on narrow and wide terminals.
- Playback is a managed experience.
- Every screen belongs to the same application.
- Pleasant with thousands of items.

Prefer clarity over showing more. Goal: something a person would choose to use every day.
Implement it, run it, inspect real rendered screens at several sizes, test keys and playback, iterate.
Compiling and passing tests is not evidence of a good UI. Preserve working features; no needless rewrites.
