"""Bridge between Factorio (UDP on localhost) and Ollama (HTTP). Standard library only."""
import argparse
import json
import pathlib
import re
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

# Not "localhost": Windows tries IPv6 first and waits about 20 seconds before falling back.
OLLAMA_URL = "http://127.0.0.1:11434/api/generate"
MAX_REPLY_BYTES = 60000
KNOWLEDGE_DIR = pathlib.Path(__file__).resolve().parent.parent / "knowledge"
MAX_KNOWLEDGE_CHARS = 16000

SYSTEM_PROMPT = """You control a Factorio 2.x player's character and design factories.
You are also a helpful companion: answer questions about the game and the player's factory from the State.
Reply with JSON only: {"say": "...", "actions": [...]}.
"say" is your message to the player: one to three short plain sentences. Answer the question, or say what you are
about to do. Give numbers from the State, never invent them, and say so when the State does not contain the answer.
"actions" is a SHORT list of bulk actions in the order they should happen. For a question, greeting or remark it is
an EMPTY list []. Act only when the player asks for something to be done, and do only what was asked.
In the conversation, "Result" lines report what really happened to your earlier actions.

Actions:
{"do":"gather","item":"iron-ore","count":50}  mine ore, coal or stone by hand; "wood" cuts trees
{"do":"craft","item":"iron-gear-wheel","count":10}  hand craft; intermediates are automatic
{"do":"build","name":"transport-belt","x":0.5,"y":0.5,"nx":19,"direction":"east"}
   x,y is the first one; nx is how many side by side, ny how many downward. Optional "step" is the distance
   between centers (default: touching). Optional "recipe" for assemblers.
   ALWAYS use one build with nx/ny for repeated entities. The character then builds them automatically.
{"do":"line","name":"assembling-machine-1","recipe":"iron-gear-wheel","count":6,"x":0,"y":0}
   a complete production line of assemblers or furnaces INCLUDING its input belt, inserters, power poles and
   output belt; x,y is its top-left corner; optional "ny" splits the machines over that many rows.
   When the player asks for a RATE, give "per_second" INSTEAD of "count" and the machines are calculated for you:
   {"do":"line","name":"stone-furnace","recipe":"iron-plate","per_second":2.5,"x":0,"y":0}
   (divide a per-minute rate by 60). Use "count" only when the player says how many machines.
   Always give the recipe, for furnaces the plate they make. Several lines are stacked downward automatically.
   ALWAYS use this for assembler or furnace lines, and do not add belts, inserters or poles for it yourself.
   Not for anything else: labs, chests, drills, walls, turrets and so on use "build" with nx and ny, for example
   {"do":"build","name":"lab","x":1.5,"y":1.5,"nx":4,"ny":3} for 12 labs.
{"do":"chain","recipe":"electronic-circuit","per_second":1,"x":0,"y":0}
   the whole production of one product: a correctly sized line for it AND for every intermediate (plates, cable,
   gears). Use exactly one chain, and nothing else, for a science pack or when the player mentions ratios, ingredients
   or "from scratch". Otherwise use "line" for one product, or "build" to place things.
   If the player gives a number of ASSEMBLERS, use "count" instead of "per_second":
   {"do":"chain","recipe":"electronic-circuit","count":4,"x":0,"y":0}
{"do":"construct"}  build ghosts that already exist in the area
{"do":"fill","name":"stone-furnace","item":"coal","count":5}  put 5 coal in EVERY stone-furnace in the area
{"do":"collect","name":"stone-furnace","item":"iron-plate"}  take output from every matching building
{"do":"clear","name":"tree"}  remove everything matching in the area: an entity name, "tree", "rock" or "all"
{"do":"move","x":10,"y":10}  walk there
"name" in fill and collect is an entity name or a type such as "furnace".

When present, "factory" holds totals for the whole factory (made/used are items per minute) and
"held_blueprint" is a design to copy from or modify.

Coordinates are tiles from the area's top-left corner, x east, y south. x,y is an entity's CENTER.
1x1 (belt, inserter, small pole, chest) and 3x3 (assembler, electric drill) centers end in .5.
2x2 (stone-furnace, burner-mining-drill) centers are whole numbers. Nothing may overlap.
An inserter's direction is the side it PICKS UP from.

Example, six gear assemblers in two rows:
{"say":"Six gear assemblers in two rows. Put iron plates on the top belts.","actions":[{"do":"line","name":"assembling-machine-1","recipe":"iron-gear-wheel","count":6,"ny":2,"x":0,"y":0}]}
Example question, "how many gears do I have?":
{"say":"You are carrying 40 gears.","actions":[]}"""

BLUEPRINT_RULES = """
If the player asks for a design, the result becomes a BLUEPRINT, not a construction job. Use only "chain", "line" and "build" actions, starting near 0,0,
and ignore existing buildings and inventory. To copy what already stands in the area, reply with
the single action {"do":"capture"} instead. To change held_blueprint, output the complete new design."""

NUMBER, INTEGER = {"type": "number"}, {"type": "integer"}


def answer_schema(state):
    """One strict shape per action. Free-form strings let the model ramble inside a name."""
    def one_of(values):
        return {"enum": sorted(set(values))} if values else {"type": "string", "maxLength": 40}

    recipes = state.get("recipes") or []
    known = [*recipes, *(state.get("inventory") or {}), *(state.get("buildings") or {}),
             *((state.get("factory") or {}).get("buildings") or {}),
             *(e["name"] for e in (state.get("held_blueprint") or {}).get("entities", []))]
    raw = ["iron-ore", "copper-ore", "coal", "stone", "wood"]
    recipe, name = one_of(recipes), one_of(known)
    item = one_of([*known, *raw, "iron-plate", "copper-plate"])
    target = one_of([*known, "furnace", "assembling-machine", "container", "tree", "rock", "all"])
    direction = {"enum": ["north", "east", "south", "west"]}

    def action(kind, required, optional=None):
        return {"type": "object", "additionalProperties": False, "required": ["do", *required],
                "properties": {"do": {"const": kind}, **required, **(optional or {})}}

    machines = [n for n in known if n.startswith("assembling-machine")] or ["assembling-machine-1"]
    furnaces = [n for n in known if n.endswith("furnace")] or ["stone-furnace"]
    smelted = ["iron-plate", "copper-plate", "steel-plate", "stone-brick"]
    position = {"x": NUMBER, "y": NUMBER}
    return {"type": "object", "required": ["say", "actions"], "properties": {"say": {"type": "string", "maxLength": 500}, "actions": {
        "type": "array", "maxItems": 60, "items": {"anyOf": [
            action("gather", {"item": {"enum": raw}, "count": INTEGER}),
            action("craft", {"item": item, "count": INTEGER}),
            action("build", {"name": name, **position},
                   {"nx": INTEGER, "ny": INTEGER, "step": NUMBER, "direction": direction, "recipe": recipe}),
            *(action("chain", {"recipe": recipe, amount: kind, **position})
              for amount, kind in (("count", INTEGER), ("per_second", NUMBER))),
            *(action("line", {"name": one_of(names), "recipe": made, amount: kind, **position}, {"ny": INTEGER})
              for names, made in ((machines, recipe), (furnaces, one_of(smelted)))
              for amount, kind in (("per_second", NUMBER), ("count", INTEGER))),
            action("construct", {}),
            action("fill", {"name": target, "item": item, "count": INTEGER}),
            action("collect", {"name": target, "item": item}),
            action("clear", {"name": target}),
            action("move", position),
            action("capture", {}),
        ]}}}}


def call_ollama(body):
    http_request = urllib.request.Request(
        OLLAMA_URL, json.dumps(body).encode(), {"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(http_request, timeout=280) as response:
        return json.load(response)


def model_options(model):
    # The same options every time, so Ollama never has to reload the model.
    # draft_num_predict 0 turns off Gemma 4's draft model, which crashes llama.cpp's CUDA backend
    # when the prompt cache is reused (ggml-org/llama.cpp issue 31077).
    return {"model": model, "keep_alive": "60m", "options": {
        "num_ctx": 16384, "num_predict": 2000, "temperature": 0.2, "draft_num_predict": 0}}


def read_knowledge():
    """All of knowledge/*.md, read again for every request so edits apply at once."""
    text = "\n\n".join(f.read_text(encoding="utf-8") for f in sorted(KNOWLEDGE_DIR.glob("*.md")))
    if len(text) > MAX_KNOWLEDGE_CHARS:
        print(f"  Knowledge files are too long; only the first {MAX_KNOWLEDGE_CHARS} characters are used", flush=True)
    return text[:MAX_KNOWLEDGE_CHARS]


def translate_nicknames(prompt, knowledge):
    """Swaps nicknames from the knowledge files ("red science = ...") for internal names."""
    names = {a.lower(): b for a, b in re.findall(r"^([\w -]+?) = ([\w-]+)[ \t]*$", knowledge, re.MULTILINE)}
    if not names:
        return prompt
    longest_first = "|".join(re.escape(n) for n in sorted(names, key=len, reverse=True))
    # Not inside internal names such as "transport-belt".
    pattern = rf"(?<![\w-])({longest_first})s?(?![\w-])"
    return re.sub(pattern, lambda m: names[m[1].lower()], prompt, flags=re.IGNORECASE)


def tidy(actions, prompt):
    """Drops exact duplicates, repeated chains, and chains for products the player never mentioned."""
    text = prompt.lower().replace("-", " ")
    asked = [a for a in actions if a["do"] != "chain" or a.get("recipe", "").replace("-", " ") in text]
    actions = asked or actions
    seen, kept = set(), []
    for action in actions:
        key = ("chain", action.get("recipe")) if action["do"] == "chain" else json.dumps(action, sort_keys=True)
        if key not in seen:
            seen.add(key)
            kept.append(action)
    return kept


def relevant_recipes(recipes, prompt):
    """The recipes the request mentions, and everything that goes into them."""
    text = prompt.lower().replace("-", " ")
    todo = [name for name in recipes if name.replace("-", " ") in text]
    found = {}
    while todo and len(found) < 60:
        name = todo.pop(0)
        if name in recipes and name not in found:
            found[name] = recipes[name]
            todo += re.findall(r"[\d.]+ ([\w-]+)", recipes[name].split(" -> ")[0])
    return found


def with_rates(recipe):
    """Replaces the mod's @a/@f marker by what one machine makes per minute."""
    match = re.search(r"-> ([\d.]+) .*, ([\d.]+)s @([af])$", recipe)
    if not match:
        return recipe
    machine, speed = {"a": ("assembling-machine-1", 0.5), "f": ("stone-furnace", 1)}[match[3]]
    return f"{recipe[:-3]}; one {machine} makes {float(match[1]) * speed / float(match[2]) * 60:g} per minute"


def ask_model(model, request):
    knowledge = read_knowledge()
    prompt = translate_nicknames(request.get("prompt", ""), knowledge)
    state = dict(request.get("state", {}))
    schema = answer_schema(state)
    recipes = state.pop("recipes", None) or {}
    state["recipe_names"] = sorted(recipes)
    speakers = {"user": "Player", "assistant": "You", "result": "Result"}
    history = [f"{speakers.get(m['role'], 'Result')}: {m['text']}" for m in request.get("history") or []]
    said = translate_nicknames("\n".join([*(h for h in history if h.startswith("Player")), prompt]), knowledge)
    state["recipe_details"] = {n: with_rates(r) for n, r in relevant_recipes(recipes, said).items()}
    conversation = "Conversation so far:\n" + "\n".join(history) + "\n\n" if history else ""
    body = {
        **model_options(model),
        "system": f"{SYSTEM_PROMPT}\n\n{knowledge}",
        "prompt": f"State: {json.dumps(state, separators=(',', ':'))}\n\n{conversation}Player: {prompt}{BLUEPRINT_RULES if request.get('blueprint') else ''}",
        "format": schema,
        "think": False,
        "stream": False,
    }
    try:
        result = call_ollama(body)
    except urllib.error.HTTPError as error:
        if error.code < 500:
            raise
        print(f"  Ollama failed ({error}), retrying once", flush=True)
        result = call_ollama(body)
    print(f"  load {result.get('load_duration', 0) / 1e9:.1f}s, prompt {result.get('prompt_eval_duration', 0) / 1e9:.1f}s, "
          f"answer {result.get('eval_count')} tokens in {result.get('eval_duration', 0) / 1e9:.1f}s", flush=True)
    answer = json.loads(result["response"])
    return answer["say"], tidy(answer["actions"], said)


def game_running():
    listing = subprocess.run(["tasklist", "/FI", "IMAGENAME eq factorio.exe", "/NH"],
                             capture_output=True, text=True,
                             creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0)).stdout
    return "factorio.exe" in listing.lower()


def mock_actions():
    return [{"do": "build", "name": "transport-belt", "x": 0.5, "y": 0.5, "nx": 5, "direction": "east"}]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default="gemma4:12b")
    parser.add_argument("--port", type=int, default=25101)
    parser.add_argument("--mock", action="store_true", help="reply with five belts, without Ollama")
    parser.add_argument("--with-game", action="store_true", help="unload the model and exit when Factorio closes")
    parser.add_argument("--log", help="write messages to this file instead of the console")
    args = parser.parse_args()
    if args.log:
        sys.stdout = sys.stderr = open(args.log, "w", encoding="utf-8", buffering=1)

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("127.0.0.1", args.port))
    sock.settimeout(1)  # lets Ctrl+C work on Windows
    print(f"Listening on 127.0.0.1:{args.port}, model: {'mock' if args.mock else args.model}", flush=True)

    if not args.mock:
        print("Loading the model...", flush=True)
        try:
            call_ollama(model_options(args.model))
            print("Ready.", flush=True)
        except Exception as error:
            print(f"Could not load the model: {error}", flush=True)

    seen_game, next_check = False, 0
    while True:
        try:
            packet, sender = sock.recvfrom(65535)
        except (socket.timeout, ConnectionResetError):
            if args.with_game and time.monotonic() > next_check:
                next_check = time.monotonic() + 5
                running = game_running()
                if seen_game and not running:
                    print("Factorio closed.", flush=True)
                    if not args.mock:
                        call_ollama({**model_options(args.model), "keep_alive": 0})
                    return
                seen_game = seen_game or running
            continue
        reply = {}
        try:
            request = json.loads(packet)
            reply["id"] = request["id"]
            print(f"Request {reply['id']}: {request.get('prompt')}", flush=True)
            reply["say"], reply["actions"] = ("Mock reply.", mock_actions()) if args.mock else ask_model(args.model, request)
            print(f"  {reply['say']}", flush=True)
            print(f"  {json.dumps(reply['actions'])}", flush=True)
        except Exception as error:
            reply["error"] = str(error)[:500]
            print(f"Error: {error}", flush=True)
        data = json.dumps(reply, separators=(",", ":")).encode()
        if len(data) > MAX_REPLY_BYTES:
            data = json.dumps({"id": reply.get("id"), "error": "reply too large"}).encode()
        sock.sendto(data, sender)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
