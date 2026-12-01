-- Twin of programs/array_build.noka.
do
  local a = {}
  local k = 0
  while k < 1000 do
    a = {}
    local i = 1
    while i <= 1000 do
      a[i] = i
      i = i + 1
    end
    k = k + 1
  end
  print(a[1000])
end
