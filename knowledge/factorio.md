# Game knowledge
Every .md file in this folder is given to the AI with each request. Edit freely; changes apply to the next request.
Do not list recipes here: the mod sends the exact ones from your running game.

## Names players use (nickname = internal name)
green circuit = electronic-circuit
red circuit = advanced-circuit
blue circuit = processing-unit
red science = automation-science-pack
green science = logistic-science-pack
gear = iron-gear-wheel
wire = copper-cable
cable = copper-cable
belt = transport-belt
assembler = assembling-machine-1

## Speeds
- Seconds per craft = recipe seconds / machine speed.
- Machine speed: assembling-machine-1 0.5, assembling-machine-2 0.75, stone-furnace 1, steel-furnace 2.
- Mining: electric-mining-drill 0.5 ore/s, burner-mining-drill 0.25 ore/s.
- A transport-belt carries 15 items/s in total (7.5 per lane), a fast-transport-belt 30.

## Flow
- Ore is mined, smelted in furnaces, then assembled. Furnaces also need fuel (coal) on the belt's other lane.
- Build consumers in ratio to producers. If a product is an ingredient of another, build its line first.
- Power: assemblers, inserters and electric drills need electricity. Burner drills and stone furnaces need coal.
- small-electric-pole: wires reach 7.5 tiles, powers a 5x5 area. medium-electric-pole: 9 tiles, 7x7 area.

## My preferences
(Write your own rules here, for example: always leave 2 free tiles between production lines.)
