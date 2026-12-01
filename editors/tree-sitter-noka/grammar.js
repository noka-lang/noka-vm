/**
 * NokaScript grammar for editor highlighting.
 *
 * This is a token-level grammar, not a full parse of the language. A file is a flat run of
 * tokens, with brackets and strings nested so that brackets match and f-string
 * interpolations hold code. It never needs to understand statements, so new syntax only
 * needs its new keyword or operator added below.
 */

const KEYWORDS = [
  'and', 'band', 'bnot', 'bor', 'bxor', 'case', 'catch', 'do', 'end', 'err', 'false', 'fn',
  'for', 'if', 'in', 'next', 'nil', 'not', 'or', 'ret', 'stop', 'this', 'true', 'while',
];

const OPERATORS = [
  '**=', '<<=', '>>=',
  '!=', '->', '==', '<=', '>=', '<<', '>>', '+=', '-=', '*=', '/=', '%=', '++', '--', '**',
  '??', '|>', '?:',
  '+', '-', '*', '/', '%', '=', ':', '#', '<', '>', '?', '!',
];

// One rule per string form: [name, prefix, has escapes, has interpolation, multi-line].
const STRING_FORMS = [
  ['plain', '', true, false, false],
  ['format', 'f', true, true, false],
  ['multi', 'm', false, false, true],
  ['multi_format', /fm|mf/, false, true, true],
];

const QUOTES = [['dq', '"'], ['sq', "'"]];

function escapeClass(ch) {
  return ch.replace(/[\\\]^-]/g, '\\$&');
}

function stringRules() {
  const rules = {};
  for (const [form, prefix, escapes, interp, multi] of STRING_FORMS) {
    for (const [qname, quote] of QUOTES) {
      let excluded = quote;
      if (escapes) excluded += '\\';
      if (interp) excluded += '{}';
      if (!multi) excluded += '\n';
      const content = new RegExp(`[^${escapeClass(excluded)}]+`);
      const open = prefix instanceof RegExp
        ? new RegExp(`(${prefix.source})${quote}`)
        : prefix + quote;

      rules[`_string_${form}_${qname}`] = $ => {
        const parts = [alias(token.immediate(prec(1, content)), $.string_content)];
        if (escapes) parts.push($.escape_sequence);
        if (interp) parts.push($.interpolation);
        return seq(
          alias(token(open), '"'),
          repeat(choice(...parts)),
          alias(token.immediate(quote), '"'),
        );
      };
    }
  }
  return rules;
}

module.exports = grammar({
  name: 'noka',

  extras: $ => [/\s/, $.comment],

  word: $ => $.identifier,

  rules: {
    source_file: $ => repeat($._item),

    _item: $ => choice(
      $.function,
      $.call,
      $.field_access,
      $.parenthesized,
      $.array,
      $.object,
      $.string,
      $.number,
      $.identifier,
      ...KEYWORDS.filter(k => k !== 'fn'),
      '_',
      ...OPERATORS,
      ',',
    ),

    // `fn name(params)` and `fn(params)`.
    function: $ => seq(
      'fn',
      optional(field('name', $.identifier)),
      field('parameters', $.parameters),
    ),

    parameters: $ => seq('(', repeat($._item), ')'),

    // `name(args)`, `name?(args)`, and `.name(args)` after an object.
    call: $ => prec(1, seq(
      field('function', choice($.identifier, $.field_access)),
      field('arguments', $.arguments),
    )),

    arguments: $ => seq(choice(token.immediate('('), token.immediate('?(')), repeat($._item), ')'),

    // `.name` and `?.name`. Keywords are allowed as field names.
    field_access: $ => seq(
      choice('.', '?.'),
      field('name', $._field_name),
    ),

    _field_name: $ => choice($.identifier, alias(choice(...KEYWORDS), $.identifier)),

    parenthesized: $ => seq('(', repeat($._item), ')'),

    array: $ => seq(choice('[', '?['), repeat($._item), ']'),

    object: $ => seq('{', repeat(choice($.pair, $._item)), '}'),

    // `key:` inside an object literal or object pattern.
    pair: $ => seq(field('key', $._pair_key), ':'),

    _pair_key: $ => prec(2, choice(
      $.identifier,
      ...KEYWORDS.map(k => alias(k, $.identifier)),
    )),

    string: $ => choice(...STRING_FORMS.flatMap(([form]) =>
      QUOTES.map(([qname]) => $[`_string_${form}_${qname}`]))),

    ...stringRules(),

    escape_sequence: _ => token.immediate(/\\./),

    interpolation: $ => seq(token.immediate('{'), repeat($._item), '}'),

    number: _ => token(choice(
      /0[xX][0-9a-fA-F]+/,
      /0[bB][01]+/,
      /\d+(\.\d+)?/,
    )),

    identifier: _ => /[a-zA-Z_][a-zA-Z0-9_]*/,

    comment: _ => token(seq('//', /[^\n]*/)),
  },
});
