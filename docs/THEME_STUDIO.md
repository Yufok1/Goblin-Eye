# Goblin Eye Theme Studio

Theme Studio adds an optional cosmetic addon, a local theme publisher, and a chat reply format to Goblin Eye. An initial installation draws the ordinary interface until you ask for a design.

## Install and use

For an existing WoWAI installation, run `node wow-ai/bridge/theme-install.js` from the Goblin Eye package. It reads the configured client directory. New chat installations can use `Setup-WoWAI.cmd --themes`. The installer refreshes the addon source and bundled artwork and preserves your published revision and imported art. Fully restart WoW after the first install and enable **Goblin Eye Theme Studio**. Restart the chat bridge after updating its software.

Open WoWAI chat. Try **“Give my Esc menu a celestial observatory design with an orbital seal and indigo metal. Keep the bags plain.”** Wait for the bridge's revision number, type `/reload`, and open the menu. `/getheme status` prints the loaded revision, the number of styled frames, your unpublished edits and any per-window rendering errors. Staging another theme while WoW is open takes effect at the next reload.

Try **“Keep the menu. Give the spellbook a vellum surface and a shard above the binding. Lock its material.”** A later request can restore just the spellbook from an earlier listed revision. Ask to unlock locked fields before restoring them. Disable styling on a window by setting its `enabled` field to false. Disable the addon and reload to return to Blizzard's visuals.

## Editing in game

Type `/getheme`, or open **Options → AddOns → Goblin Eye Theme Studio** and choose **Open Theme Studio**. The editor offers every setting the AI uses: the window picker (or **All windows**), styling on or off, Blizzard's art (hide, recolor or keep), material, colors from the color picker or as typed hex, opacity, trim width, glow, title color, size and font, ornament layers (add, remove, and edit their shape, anchor, offset, size, line width, color, opacity, angle, pulse and artwork), the dials the AI defined, and restoring a window from one of the last eight revisions. **Open** shows the selected window so you can watch edits land. Changes apply at once, without a reload.

A gold dot marks a setting you edited. The box at the right of a setting is its AI lock: the AI won't change that setting, and your own edits still apply. **Reset window** and **Reset all** (or `/getheme reset`) drop your edits so the published theme shows.

Your edits are saved with the addon and sit on top of the published theme. WoW writes them to disk on `/reload` and logout. From then on, the AI can see them, and its next publish first saves them as their own revision, **Your in-game edits**, then applies its change on top. Either of you can restore the other's revision. Edits you make after your last reload stay on top of a new revision until the AI has seen them. Edits that the publisher can't apply, such as artwork that is no longer installed, are skipped and listed in the chat reply.

## What the renderer supports

The renderer decorates named native windows as they become available. The catalog includes Esc, spellbook, bags, character, talents, quests, map, bank, auction, vendors, mail, trade, professions, settings, friends, guild, loot, trainer and WoWAI chat. A client build or replacement addon can provide different frames. The initial renderer styles window surfaces, edges, titles where available, and ornaments. Individual item slots, spell buttons, menus inside third-party addons, and nested panes need their own adapters.

Colors, opacity, edge width, glow, title fonts and title size are independent. The `native` field decides what happens to Blizzard's own window art. `replace` (the default) hides its backgrounds and borders so the theme surface shows. `tint` keeps their shapes and recolors them, backgrounds with the surface color and edges with the trim. `keep` leaves them untouched, and Blizzard's backdrop can then cover the theme surface. In Forever, the spellbook pages and the talent tree are panes inside one shared window. The `spellbook` window styles that outer frame, and each pane gets its own surface. Ornament layers go on the pane, because the pane covers the middle of the window. Each window supports up to 24 anchored art layers including lines, rectangles, diamonds, rings, and tinted textures. Layers accept size, offset, angle and opacity. Art and rectangles also support pulsing. Texture placement uses UI units and the window's anchors. Original materials and motifs include vellum, hammered iron, a cut crystal, star field, and orbital seal. Models can compose these into a new design or import original art. Protect legibility by keeping large ornaments away from interactive content.

Define a named dial by binding its 0–1 position to numeric ranges on one or more windows. For example, the same value can drive menu glow from 0.1 to 1 and bag glow from 0 to 0.2. Each dial's current position is saved, so a request like "halfway back" can start from it. Use a window-specific lock to preserve a field. A request with an old base revision returns the revision to refresh. Publication stores the revision history and rendered values in one atomic replacement of the preinstalled `GoblinEyeThemes/Published.lua`. Latest history is bounded by size and count. Replacing or deleting this file outside Goblin Eye can discard your local history.

## Native Edit Mode

Ask chat to stage a player, focus, or target frame position. Coordinates are WoW UI units from screen center, with positive X right and positive Y up. After publishing and reloading, open Edit Mode outside combat and type `/getheme layout`. Theme Studio copies the active layout and opens Blizzard's new-layout dialog. Name and save the copy to use it. Switch back using Blizzard's layout selector. The native layout has its own lifecycle once saved. Other HUD systems and relative nudges are future adapter work.

## Desktop agent tools

Register a separate local stdio MCP server in the chosen desktop client. Set the command to `node` and its sole argument to the absolute path of `wow-ai/bridge/theme-mcp.js` in this installation. It uses the same configured client as in-game chat. The research MCP server retains its existing tool set.

- `describe_theme` returns the current revision, available windows and artwork, styles, locks, dials, history, command schema and the player's in-game edits that no revision includes yet. Pass `scope` for the effective style on a single window.
- `publish_theme` accepts a base revision, label and bounded edits, dial changes, layout proposal or scoped restore. Inspect before publishing. Use `scope: "all"` for common values and then override individual windows.
- `import_theme_art` accepts an asset name and base64 TGA. Use uncompressed 32-bit TGA, power-of-two sides up to 1024 pixels. The content-addressed ID can be used as a material or art layer. Restart the client after installing new art. Supply the image through an image-generation or file tool as needed.

For interactive chat, the bridge gives the model the supported fields and accepts one structured `wowtheme` block. Chat and desktop tools share validation, locks, history, and the publisher. Both report publication before the game reloads. A scoped restore preserves field locks. The restored artwork, dials and native layout proposal come from the named revision when restoring all surfaces.

## Verification

Run `node --test wow-ai/tests/theme_test.js` with the project's development dependencies installed. The addon's `Schema.lua` is generated from the publisher schema; after changing `theme-schema.js`, run `node wow-ai/bridge/theme-studio.js --schema`. Live checks should include opening and reopening Esc, switching spellbook pages, switching combined bag mode, opening a load-on-demand window, and comparing the layout copy to the original. Open the same windows on a second UI scale to check legibility and click access.

