-- Twin of programs/object_fields.noka.
do
  local p = {x = 0, y = 0, vx = 1, vy = 2}
  local i = 0
  while i < 1000000 do
    p.x = p.x + p.vx
    p.y = p.y + p.vy
    i = i + 1
  end
  print(string.format("{x: %d, y: %d, vx: %d, vy: %d}", p.x, p.y, p.vx, p.vy))
end
