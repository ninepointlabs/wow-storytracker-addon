# StoryTracker — WoW Character Chronicle Addon (Forever)

Records every detail of your WoW Forever (client 1.60.x) journey for storytelling.

**This is the Forever version. For Retail, see [wow-storytracker-addon-retail](https://github.com/ninepointlabs/wow-storytracker-addon-retail).**

## What It Tracks

Every session is recorded to SavedVariables with timestamps, zones, and details:

| Category | What Gets Recorded |
|----------|-------------------|
| **Quests** | Accepted, completed, abandoned — with names and levels |
| **Zones** | Every zone, subzone, and continent change |
| **Levels** | Your dings and your party members' dings |
| **Deaths** | Where, who killed you, and with what ability |
| **Dungeons** | Entered, bosses killed, completed (via ENCOUNTER_END) |
| **Loot** | Rare, epic, and legendary items — plus mounts |
| **Reputation** | Every faction standing change |
| **Professions** | Skillups and recipes learned |
| **Gold** | Earned, spent, and session net totals |
| **Combat** | Notable elite/rare/world boss kills |
| **Social** | Guild join/leave, party/raid formation |
| **PvP** | Honorable kills, battlegrounds, duels |
| **Sessions** | Login/logout times, duration, zones |

## Compatibility

**WoW Forever only** (client 1.60.x, interface 16001). Does not work on Retail.

Forever installs as the `_forever_` client folder, not `_classic_era_` or
`_classic_beta_`.

## Installation

1. Download the latest release from the [Releases page](https://github.com/ninepointlabs/wow-storytracker-addon/releases)
2. Extract to `World of Warcraft/_forever_/Interface/AddOns/StoryTracker/`
3. Works immediately — no configuration needed

## How It Works

StoryTracker hooks into WoW's event system and records structured data to
`StoryTrackerDB` SavedVariables. On logout or `/reload`, the file
`WTF/Account/<account>/SavedVariables/StoryTracker.lua` is written to disk.

A companion tool (in the [storytracker repo](https://github.com/ninepointlabs/wow-storytracker))
reads that file, detects new events since the last report, and feeds them
to an AI that composes narrative blog posts at [myazerothlife.com](https://myazerothlife.com).

## Screenshots

StoryTracker takes a screenshot (WoW's own `Screenshot()`, saved to the
game's `Screenshots` folder) about 0.75 s after each story moment, so blog
posts can use them:

- quest turn-in
- level up
- achievement earned (only if the Forever client fires `ACHIEVEMENT_EARNED`;
  1.60 may have no achievements)
- boss kill (successful `ENCOUNTER_END`)
- first visit to a zone (tracked per character; zones already in your
  history count as visited)
- other story moments: entering a dungeon or battleground, battleground
  result, notable (rare/elite) kills, new mounts, epic or better loot,
  duels, joining a guild, reputation standing increases, and deaths
- optionally every 15 minutes, only when you're out of combat, not on a
  loading screen and not AFK

At most one screenshot is taken per 20 seconds; when two moments land
together (a turn-in that dings) the shot is labelled with the bigger one.
With "hide UI" on, the interface is hidden for the shot when you're out of
combat; in combat it is never touched.

Each shot is logged to `StoryTrackerDB.screenshotLog` with its time, the
`WoWScrnShot_MMDDYY_HHMMSS` file name WoW gives it, what happened, the zone
and subzone, and the character's name, realm and level. Entries older than
30 days are dropped from the log.

**Addons cannot delete files**, so StoryTracker never removes screenshots.
Clean up the `Screenshots` folder outside the game.

## Photo mode

Take your own pictures of pretty scenes, framed by hand with the interface
hidden. Each one is logged with its details so `tools/wowshots.py` (below)
can file it for the photo album.

**Bind the keys** (there are no default keys): Esc → Options → Keybindings
(Key Bindings in older menus) → AddOns → **StoryTracker**, then set:

- **Photo mode: frame (hide UI)** — the frame key
- **Photo mode: take photo** — the shutter
- **Photo mode: select area (drag)** — optional, to crop to part of the screen

Or use `/storytracker frame`, `/storytracker photo` and `/storytracker area`
(also `/st frame` and so on, unless another addon already owns `/st`).

**Frame mode** hides the whole interface so you see a clean scene. You can
still move, turn and zoom the camera as usual. Press the frame key again, or
**Esc**, to bring the interface back. It also comes back by itself when you
enter combat, hit a loading screen or log out.

**Select area** (optional): press the area key (it turns frame mode on if
needed). The screen dims a little: **left-drag** a rectangle. A gold outline
shows the area, and the mouse goes back to the camera. Press the area key
again to redraw it; a plain click clears it (full screen again);
right-click stops selecting and keeps the area you had. The outline is
hidden for the shot itself. Leaving frame mode forgets the area. WoW always
saves the full screen, so the area is logged with the photo (`crop`, as
fractions of the screen) and `wowshots` crops the copy it files.

**Shutter** takes the picture. In frame mode the interface is already
hidden; otherwise it is hidden just for the shot and shown again right
after (whatever the `shots hideui` setting says).

**Combat:** WoW does not let addons hide the interface in combat. Frame mode
can't be turned on in combat, and entering combat turns it off. The shutter
still works in combat, but the HUD will be in the picture (logged as
`hud = "shown"`).

Each photo goes into `StoryTrackerDB.screenshotLog` like the automatic
shots, with `event = "photo"` and `source = "MANUAL"`, plus map position
(`x`, `y` in percent, 1 decimal, when the map has one), `mapID`, `target`
(your target's name, if any), `gameTime` (in-game time, `HH:MM`) and `hud`
(`hidden` or `shown`), and `crop` (`x`, `y`, `w`, `h`, fractions of the
screen from the top-left) when an area was selected. Photos are never dropped from the log by the 30-day
limit: they are few, and the script needs their entry to file them. A photo
also counts as a shot for the automatic 20-second limit, so a story moment
right after a photo doesn't take a second, near-identical picture.

The picture itself is written to the `Screenshots` folder at once, but its
log entry only reaches disk when WoW writes SavedVariables: at **logout or
`/reload`**. Run the script after that.

## wowshots: file photos for the album

`tools/wowshots.py` (Python 3, standard library only) reads the
SavedVariables file and the `Screenshots` folder. For each logged photo
(`event = "photo"`) whose image exists, it **copies** the image to
`~/wowshots/<Character name>/<file>` and writes `<file>.md` next to it with
the front matter the blog's photo gallery reads (title, date, alt text,
zone, subzone, coords, target, game time, hud, character). It never moves,
changes or deletes anything in the game folders, never copies an image
twice and never overwrites an existing `.md` file, so edit those freely.

Photos taken with a selected area are cropped to it with ImageMagick
(`magick`, ImageMagick 7); only the cropped picture goes in the album folder
(the full original stays in `Screenshots`). If `magick` isn't installed or
cropping fails, the full image is copied and the sidecar gets an extra
`crop: "x, y, w, h"` line (fractions) instead.

```sh
python3 tools/wowshots.py --dry-run   # show what would be copied
python3 tools/wowshots.py             # copy new photos, print a summary
```

Defaults point at this machine's Forever install; override with
`--savedvars <StoryTracker.lua>`, `--screenshots <folder>` and
`--out <folder>`.

Tests: `python3 -m unittest discover -s tests` (script) and
`lua tests/screenshots_test.lua` (addon).

## Slash Commands

- `/storytracker` — show event and session count
- `/storytracker debug` — toggle debug mode
- `/storytracker shots` — show screenshot settings
- `/storytracker shots on|off` — turn auto-screenshots on or off (default on)
- `/storytracker shots <event> on|off` — per event: `quest`, `levelup`,
  `achievement`, `boss`, `newzone`, `story` (all default on)
- `/storytracker shots timer on|off|<minutes>` — timed shots (default on,
  every 15 minutes; 1-120)
- `/storytracker shots hideui on|off` — hide the UI for shots when out of
  combat (default off)
- `/storytracker shots log` — show the last few logged screenshots
- `/storytracker frame` — photo mode: hide or show the interface (`/st frame`)
- `/storytracker photo` — photo mode: take a photo (`/st photo`)
- `/storytracker area` — photo mode: drag out an area to crop to;
  `/storytracker area clear` goes back to full screen
- `/storytracker about` — show version, license, support contact, privacy
  summary, and your WoW client build (copy that line into a support email to
  help@ninepointlabs.com)

## License

MIT © 2026 Nine Point Labs

## Privacy

StoryTracker has no network access (WoW addons can't use the internet). It
records the categories above for your own character, saved by WoW to
`WTF/Account/<account>/SavedVariables/StoryTracker.lua`. Other players' names
are saved only from your group roster, party level-ups, duels, honorable kills,
whoever killed you, and your target when you take a photo; no player chat is
read or saved. Screenshots are saved by WoW
to its `Screenshots` folder; the log records when and where each was taken
(for photos also the map position, target and in-game time). The file stays on your
computer — nothing leaves it unless you run the companion tool or share the
file yourself. To clear it, log out and delete that file (and
`StoryTracker.lua.bak`). `/storytracker about` prints the same summary in game.