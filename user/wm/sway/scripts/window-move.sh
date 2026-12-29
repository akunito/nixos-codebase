#!/bin/sh

DIRECTION=$1
MOVE=$(swaymsg -t get_tree | jq -r --arg way "$DIRECTION" '
    {left: [-1, 0], right: [1, 0], up: [0, -1], down: [0, 1]}[$way] as $d | select($d)
    | [.nodes[] | select(.name != "__i3")] as $outputs
    | first($outputs[] | .rect as $o | .nodes[].floating_nodes[]
        | select(any(.. | objects; .focused == true) and (any(.nodes[] | .. | objects; .fullscreen_mode? > 0) | not))
        | (if $d[0] != 0 then $o.width else $o.height end / 20 | floor) as $n
        | .rect as $r | def seen($by): any($outputs[].rect; $r.x + $d[0] * $by < .x + .width and .x < $r.x + $d[0] * $by + $r.width
            and $r.y + $d[1] * $by < .y + .height and .y < $r.y + $d[1] * $by + $r.height);
          if seen($n) or ((seen(0) | not) and any($outputs[].rect; $d[0] * (.x - $r.x) + $d[1] * (.y - $r.y) > 0)) then "[con_id=\(.id)] move \($way) \($n) px" else "stay" end)')

if [ "$MOVE" = stay ]; then
    :
elif [ -n "$MOVE" ]; then
    swaymsg "$MOVE"
else
    swaymsg move "$DIRECTION"
fi
