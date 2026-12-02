# Reads Claude Code's `rate_limits` object; writes a line per subscription
# window: its name, a bar, the percentage used, and what is left, the time
# remaining, when it resets and when usage at its pace runs out, separated
# by tabs. Nothing without either window. A window that is absent or has
# reset is idle until the next message starts it: 0% used, `100% idle`.
#
#   5h ▀▀▀▀  37%  1h23m →    14:00 ⚠    12:07
#   7d ▀▀▀▀  54%  3d22h →Fri 11:00 ⚠Fri 02:28
#
# The bar is 20 upper-half blocks. The top half of each is usage, red where
# used and green where left; the bottom half is time, blue where passed and
# grey where left. Red reaching past blue means usage is ahead of time; two
# halves of one cell can't drift apart, as two lines of bars can. In the
# window's first tenth, when the pace says little, both are just rounded.
# After it, usage at a pace within a tenth of 1 is drawn level with time;
# else, where it rounds to the same cell as time, a cell further off (or
# time is, at the bar's ends). So level means on schedule, and only that.
#
# The run-out time is where a straight line from the window's start through
# the usage now reaches 100%: `∞` with no usage, or later than a window
# past the reset; none in the window's first tenth. It is coloured by the
# pace, the share used over the share of time passed: green to 0.8, yellow
# at 1, red from 1.5. Times are local, the weekday blank for today, and
# every window's text has one width, padded where it has no run-out time
# while another has one, so that the bars and times line up however they
# are stacked.
def cells($f): [([$f, 0] | max), 1] | min * 20 | round;
def pace: .used_percentage / 100 / .passed;
def early: .passed < 0.1;
def bar: [cells(.used_percentage / 100), cells(.passed)] as [$u, $t] |
  (if early then [$u, $t]
   elif (pace - 1 | fabs) <= 0.1 then [$t, $t]
   elif $u != $t then [$u, $t]
   elif .used_percentage / 100 < .passed then if $u > 0 then [$u - 1, $t] else [$u, $t + 1] end
   elif $u < 20 then [$u + 1, $t] else [$u, $t - 1] end) as [$used, $passed] |
  [range(20) | "\u001b[38;5;\(if . < $used then 196 else 34 end);48;5;\(if . < $passed then 67 else 238 end)m▀"] |
  add + "\u001b[0m";
def clamp01: [[., 0] | max, 1] | min;
def lpad($n): tostring | (" " * ([$n - length, 0] | max)) + .;
# `Tue 06:00`, or `    14:00` today.
def when: if strflocaltime("%F") == (now | strflocaltime("%F")) then strflocaltime("    %H:%M") else strflocaltime("%a %H:%M") end;
# `45m`, `1h23m`, `23h59m`, `3d11h`, from seconds: at most 6 wide.
def remaining: floor | (. / 86400 | floor) as $d | (. % 86400 / 3600 | floor) as $h | (. % 3600 / 60 | floor) as $m |
  def two: tostring | if length < 2 then "0" + . else . end;
  if $d > 0 then "\($d)d\($h | two)h" elif $h > 0 then "\($h)h\($m | two)m" else "\($m)m" end;
# From green (0,3,0) to yellow (5,5,0) to red (5,0,0) in the colour cube.
def colour($pace):
  (($pace - 0.8) / 0.2 | clamp01) as $up | (($pace - 1) / 0.5 | clamp01) as $down |
  16 + 36 * ($up * 5 | round) + 6 * (3 + $up * 2 - $down * 5 | round);
def runout:
  if early then null else
    (if .used_percentage == 0 then "        ∞" else
       (.resets_at - .length + .passed * .length / (.used_percentage / 100)) as $at |
       if $at > .resets_at + .length then "        ∞" else $at | when end
     end) as $at |
    "\u001b[38;5;\(colour(pace))m⚠\($at)\u001b[0m"
  end;
def figures:
  ((100 - .used_percentage) | [., 0] | max | round | lpad(3)) as $left |
  if .resets_at then "\($left)% \(.resets_at - now | remaining | lpad(6)) →\(.resets_at | when)"
  else "\($left)% idle" + " " * 13 end;
def window($name; $length):
  (if (.resets_at // 0) > now then . else {used_percentage: 0} end) + {name: $name, length: $length} |
  . + {passed: (if .resets_at then 1 - (.resets_at - now) / $length else 0 end)} |
  . + {runout: (if .resets_at then runout else null end)};
select(.five_hour or .seven_day)
| [(.five_hour | window("5h"; 18000)), (.seven_day | window("7d"; 604800))]
| (any(.runout) | if . then " " * 11 else "" end) as $blank
| .[] | [.name, bar, .used_percentage, figures + (if .runout then " " + .runout else $blank end)] | @tsv
