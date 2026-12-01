; Later patterns override earlier ones, so general rules come first.

(number) @number

(string "\"" @string)
(string_content) @string
(escape_sequence) @string.escape

((comment) @comment
  (#not-match? @comment "^///"))
((comment) @comment.doc
  (#match? @comment.doc "^///"))

[
  "case" "catch" "do" "end" "err" "fn" "for" "if" "in" "next" "ret" "stop" "while"
  "and" "or" "not" "band" "bor" "bxor" "bnot"
] @keyword

["true" "false"] @boolean
"nil" @constant.builtin
["this" "_"] @variable.special

[
  "+" "-" "*" "/" "%" "**" "=" ":" "#" "<" ">" "?" "!"
  "==" "!=" "<=" ">=" "<<" ">>" "??" "|>" "->" "?:" "." "?."
  "+=" "-=" "*=" "/=" "%=" "**=" "<<=" ">>=" "++" "--"
] @operator

["(" ")" "[" "]" "{" "}" "?(" "?["] @punctuation.bracket
"," @punctuation.delimiter
(interpolation ["{" "}"] @punctuation.special)

((identifier) @constant.builtin
  (#eq? @constant.builtin "dt"))

(field_access name: (identifier) @property)
(pair key: (identifier) @property)

(parameters (identifier) @variable.parameter)

(function name: (identifier) @function)
(call function: (identifier) @function)
(call function: (field_access name: (identifier) @function.method))

((call function: (identifier) @function.builtin)
  (#any-of? @function.builtin
    "abs" "acos" "asin" "atan2" "camera" "ceil" "char" "circ" "circf" "clamp" "clip" "cls"
    "color" "concat" "cos" "cpu" "each" "error" "exit" "filter" "find" "floor" "get_arg"
    "gget" "gset" "insert" "key" "keyboard" "keyp" "keys" "len" "lerp" "line" "lower" "map"
    "max" "mem" "mget" "min" "mset" "ord" "pal" "palt" "pget" "pick" "pop" "print" "pset"
    "push" "rect" "rectf" "remove" "replace" "reverse" "rnd" "round" "seed" "sget" "shift"
    "sign" "sin" "sort" "split" "spr" "sqrt" "sset" "sub" "tan" "text" "time" "tonum" "tostr"
    "touch" "touchp" "trim" "type" "typed" "upper" "vals"))
