*Disclaimer*: This mod is still in active development, balance and features may change with next versions.

An add-on for [Power Overload](https://mods.factorio.com/mod/PowerOverload). 
Power is lost along the wires between transformers, depending on distance, pole type and load.
Runs a DC power flow simulation on every power network.
Every loss is visible in the electric network statistics.
Check out the notebooks in the github page for a detailed explanation of how the mod works and for some cool graphs!

## How it works

This mod simulates power transmission losses.

Every power network is simulated with a DC power flow model (a Kirchhoff solve): power splits over parallel lines by resistance, and each wire loses more the more power it carries. Sources are transformer outputs and generators (including lightning rods, collectors and discharging accumulators, with what they actually send out); loads are machines, transformer inputs and charging accumulators. Networks with generators and no transformer, such as a self-sufficient Fulgora island, work the same way.

Machine load is spread evenly over the network's poles with a supply area.

**How it's done.**

* Each transformer pays the losses on the power it supplies; generators pay for the wires from
  them to the machines and transformers they feed.
* Losses are drawn by hidden consumers: **Line loss** and **Transformer losses** (inefficiency
  plus core loss). They appear in the electric network statistics like any other consumer.

Details and worked examples are in **FAQs.txt**.

## Interface

* **Hover** a transformer: power drawn and "Loss upstream" (total upstream loss); optionally
  "Loss downstream" (line loss of the next segment). Coloured green < 10%, yellow < 50%, red.
* **Transformer panel**: upstream, the total loss and the power received; downstream, the total
  loss and the power supplied after all losses. Hovering a total shows its line loss, inefficiency
  and core loss. With the per-player setting "Transformer panel: show detailed info": every loss
  row by row, with tooltips, and "Hover information" checkboxes for that transformer's hover.
* **Line loading** (map view): power on each wire, green to red up to the busiest.
* **Line losses** (map view): power lost on each wire, green to red across all wires on the
  surface. Diamonds show each transformer's total upstream loss.
* **Networks** (map view): each pole in the colour of the transformer or generators sending it the
  most power.
* **Line Loss Toolkit** (with any view on), ticks remembered for each view:
  * **Total power loss on (surface)**: capacity, power generated and its peak, satisfaction, power
    delivered to machines, and every loss (line loss, inefficiency, core loss), each as % of generated.
  * **Power loss in network**: the network of the pole hovered last:
    power in and out, its losses, its most loaded wire and the transformers feeding it. With
    **Highlight network on map** ticked, the map shows it in white, every other wire in black.
  * **Plot feeders**: for a transformer, or a hovered pole's network, the transformers feeding
    it (with their share) and its generators are marked on the map and listed, each with a
    **Show** button.
  * **Line loading mapview options**: **Show loading as % of rating** (each wire against the weaker
    of its two poles, yellow above 60%, red above 80%). **Line losses mapview options**: **Show loss
    as % of power carried** (each wire by the share of its power lost on it).
* Power Overload's network colouring and pole text are hidden while a view is on.
* Poles at 90% of their rating or more raise an alert with a map pin (the 10 busiest), before the
  overload check acts above 100%.

All three shortcuts can be bound to keys.

## Poles and crafting menu

**Transmission poles.** Every pole Power Overload rates like a big electric pole or more (huge poles, fuses, other mods' poles) is a **transmission pole**: no supply area, but transfers power more efficiently.
Ratings follow Power Overload's defaults (raised by mods like Krastorio 2); the huge electric pole defaults to 10/3 of the big pole (1 GW in the base game), all adjustable.
To power machines, step down to distribution poles through a transformer. You can wire transmission poles straight to distribution poles, but those wires have a resistance penalty to avoid exploits.

**Compact substation.** You might want to better control what a substation feeds or is fed by. This substation is exactly like a vanilla one, but with a medium pole's supply area.

**Crafting menu.** An **Energy** tab (adapted from Energy Category, see credits) holds the energy items in rows by what
they do: steam, electricity, storage, heat, and three rows for power lines: transmission poles,
distribution poles, transformers. With Energy Category installed, its tab is used.

## Settings

**Map**

| Setting | Default | Effect |
|---|---|---|
| Line losses | on | Turns line losses and their displays on or off |
| Line loss per tile (%) | 0.025 | Loss per tile of resistance-weighted distance; a wire loses this at a quarter of its weaker pole's rating, never less than a tenth of it, never more than 95% |
| Mixed wire resistance multiplier | 2 | Resistance of wires between a transmission pole and a distribution pole; 1 turns it off |
| When a pole is overloaded | Destroy | Destroy, damage or catch fire, checked against the local power |
| Transformer efficiency | 0.99 | Energy out per energy in |
| Transformer core loss (%) | 0.1 | Constant loss of a switched-on transformer, % of its rating; 0 turns it off |

Power Overload settings locked by Line loss: transformer efficiency at 1, "When power pole is
overloaded" at Nothing.

**Per player**

| Setting | Default | Effect |
|---|---|---|
| Transformer panel: show detailed info | off | Every loss row by row |
| Transformer panel: unify power unit | off | Every power figure in the unit of the largest |
| Transformer panel: input − output check | off | Adds input − output next to the total loss |
| Neglect feeders with low power contribution in the feeders panel | on | Off: lists every feeder on the network, including those sending a negligible share |
| Simulation panel: show script time | off | Measures each refresh with Factorio's profiler |

## Gameplay

* Carry power far on big or huge poles; step down close to the factory.
* Parallel transmission lines share the load and lose less than one busy line.
* Feed large networks from several sides.
* Every transformer in a chain costs inefficiency and core loss: don't stack them without reason.
* Put step-up transformers in the middle of generator fields, and local generation (solar) next to
  hungry machines far from the transformers.
* Use the line losses view to find the wires losing most, and the Total power loss panel to see
  where the losses add up.

## Performance and notes

**Performance**

* Losses are recomputed every 5 s by a background job spread over many ticks, so a large base
  causes no spikes. Each network's topology (and its factored matrix) is rebuilt when wires or
  generators change, and every 60 s. The Simulation tick in the Line Loss Toolkit shows how it runs, and the three biggest networks
  with a Show button (camera there, the network in red, every other wire in blue).
* Wires are read from a cached copy; a background check compares 20 cached poles per tick with the
  game.
* Power is measured once a second; losses follow load changes within a few seconds.
* Check the cost on your save with `show-time-usage` (F4 debug settings).

**Notes**

* Power Overload's high- and low-priority transformers are hidden, so they don't interfere with how
  this mod assigns generators and consumers to transformers.
* A wire added or removed inside a network is picked up by the background check: a few seconds on a
  5,000-pole base, longer on bigger ones.
* Power from generators pays the loss on its route too, also in networks without transformers.
* Older saves are upgraded automatically. From 0.2.2 huge poles are rated 1 GW: huge lines carrying
  more overload after updating.

## Credits and licence

* Built on [Power Overload](https://mods.factorio.com/mod/PowerOverload) by Xorimuth (Tom Burrows),
  and uses parts of its code.
* The Energy tab is adapted from [Energy Category](https://mods.factorio.com/mod/EnergyCategory) by
  Lumme (MIT), including its tab icon; the idea of moving every pole there from
  [Power poles in energy tab](https://mods.factorio.com/mod/power-poles-in-energy-tab) by Ander_PC_.
* MIT licence (see LICENCE.txt).
