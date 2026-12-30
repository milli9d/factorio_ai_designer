# AI Factory Designer

1. In Steam: Factorio > Properties > Launch options, enter exactly:
   `"C:\Users\YOUR_NAME\AppData\Roaming\Factorio\mods\factorio_ai_designer\launch.cmd" %command%`
   (with your Windows user name; the quotes matter).
   This starts the sidecar with the game and stops it (freeing GPU memory) when you quit.
2. Ollama must be running. The sidecar has no window; its messages are in `%TEMP%\ai_designer_sidecar.log`
   ("Ready." means the model is loaded).
   To run it by hand instead: `py -3 sidecar\main.py` and launch the game with `--enable-lua-udp=25100`.
3. In game press Ctrl+Shift+A, type a request and click **Send**. **Stop** halts your character.

The window is a chat: ask questions ("what is my factory short of?"), give orders, and follow up on earlier ones.
Enter sends. Questions do not interrupt what your character is doing. **New chat** forgets the conversation.

**Area:** draw one with **Select area** (max 64 x 64). Without one, the 64 x 64 tiles around you are used.

**Result**
- *My character does it*: walks, gathers, crafts, builds, fills, collects and clears with your own items.
- *Ghosts only*: places ghosts and nothing else.
- *Blueprint in my hand*: a new blueprint item, or a copy of the selected area.

**Context:** the area, your inventory, unlocked recipes and whole-factory totals are sent with each message.
Untick the box to leave the totals out, or tick the other one to add the blueprint you are holding.

**Production chains:** ask for "45 red science per minute" or "green circuits from scratch, 4 assemblers" and
the mod sizes every step from the recipe data. The lines are separate: connect them with belts, and supply the ore and coal.

**Knowledge:** put facts, nicknames and your own preferences in `knowledge/*.md`. The AI reads them with
every request, so edits apply immediately. Recipes come from the running game, including modded ones.

Buildings are only removed inside an area you selected yourself.
