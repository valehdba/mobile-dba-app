# Design variants

**Status: applied as themes (F26).** Calm is the default; Console, Signal and Classic (the old look) are chosen in Settings > Appearance. Not built from these mock-ups: the bottom tab bar, trend lines and swipe-to-end.

Three directions for the app's look and feel, drawn with the same data so they can be compared fairly. They are **mock-ups (HTML rendered to PNG), not the real app**:
nothing in the app has changed. Pick one (or mix parts of them) and it can be applied screen by screen.

Every variant shows the same three screens: **Databases** (home list), **Sessions** (with the filter and a kill action) and **Health** (one database).
The numbers are made up. The images are iPhone-sized (393 x 852 pt, @2x). To redraw them, run the generator in the scratchpad (or ask for a re-render).

| | A. Calm | B. Console | C. Signal |
|---|---|---|---|
| Feeling | Clean, friendly, light | Dense, technical, terminal-like | Bold, status first, colourful |
| Theme | Light (dark version easy) | Dark only | Dark with strong colour |
| Best for | Occasional checks, showing a screen to someone | Heavy daily use, many sessions on screen | A glance at "is anything on fire" |
| Information per screen | Medium | Highest | Lowest |
| Touch comfort | High (big cards) | Medium (small rows) | High (big tiles, swipe actions) |
| Risk of looking like a toy | Low | Low | Medium |
| Effort to apply | Medium: restyle lists into cards, add a tab bar | Medium: new row component, selection mode (which F14 needs anyway) | Highest: new home, tile layout, custom tab bar, swipe actions |

---

## A. Calm

Soft cards on a light grey background, one teal accent, large titles, a summary card at the top ("2 need attention") and a floating tab bar.
Each database card carries its three most useful numbers and a small trend line. Colour is used only for status.

| Databases | Sessions | Health |
|---|---|---|
| ![](docs/design-variants/A-calm-home.png) | ![](docs/design-variants/A-calm-sessions.png) | ![](docs/design-variants/A-calm-health.png) |

**Good:** easy to read outdoors and at a glance; the summary card answers "is everything fine" before anything else; rings on Health are quick to read.
**Cost:** fewer sessions per screen; the trend lines need history the app does not keep yet (idea F21), so at first they would be hidden or filled from the current refresh only.

## B. Console

A DBA's terminal in the pocket: monospace numbers, a KPI strip (DBS / OK / WARN / CRIT / DOWN), thin rows with a coloured edge, filters as small tags, and a selection mode with a red action bar
that shows the SQL that will run. This is the closest match to what the app already is (lists of sessions) and to F14's bulk actions.

| Databases | Sessions | Health |
|---|---|---|
| ![](docs/design-variants/B-console-home.png) | ![](docs/design-variants/B-console-sessions.png) | ![](docs/design-variants/B-console-health.png) |

**Good:** most information per screen; the kill/bulk flow is visible and cautious; the search box is a command line (`user:app state:idle_in_tx>30m`), which fits the existing search syntax.
**Cost:** small text and small touch targets; less welcoming; needs a light theme if you ever want one.

## C. Signal

The home screen is sorted by urgency: the worst database is a big red tile with its one number that matters ("4m 12s" of lag), then amber, then small green tiles. Sessions are cards with a colour stripe and a big duration;
swiping a card reveals **Cancel query** and **End session**. A flat tab bar with a filled pill for the current tab.

| Databases | Sessions | Health |
|---|---|---|
| ![](docs/design-variants/C-signal-home.png) | ![](docs/design-variants/C-signal-sessions.png) | ![](docs/design-variants/C-signal-health.png) |

**Good:** the fastest "what needs me first" of the three; very clear status; swipe actions are quick.
**Cost:** swipe-to-end is a little too quick for a destructive action: it would still open the existing SQL preview, Face ID and confirmation. Loud colours; the home screen hides the quiet databases in small tiles.

---

## Things all three would change in the real app

- A **tab bar** replaces today's segmented control and Tools menu (Databases, Sessions, Health, Tools, Settings). Where Tools and Settings live is the biggest structural decision.
- The status colours stay the same as today (green / amber / red / grey) so nothing already learned is lost.
- Face ID, the SQL preview, the typed confirmation and the per-database kill switch stay exactly as they are, whatever the look.

## Not decided yet (your call)

1. Which variant, or which parts of which (for example Signal's home with Console's sessions).
2. Light, dark, or follow the phone setting.
3. Whether to apply it to every screen at once or start with Home and Sessions.
