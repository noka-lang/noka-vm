-- Twin of programs/array_index.noka.
do
  local a = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }
  local i = 0
  while i < 1000000 do
    local j = i % 10 + 1
    a[j] = a[j] + 1
    i = i + 1
  end
  print("[" .. table.concat(a, ", ") .. "]")
end
