; The grammar comes without a query for highlighting.

(comment) @comment
(numeric_lit) @number
[(bool_lit) (null_lit)] @constant
["for" "in" "if" "else" "endfor" "endif"] @keyword

[
  (quoted_template_start)
  (quoted_template_end)
  (heredoc_start)
  (heredoc_identifier)
  (template_literal)
] @string

(identifier) @variable
(block . (identifier) @keyword)
(block (string_lit) @string)
(attribute (identifier) @property)
(object_elem key: (expression (variable_expr (identifier) @property)))
(function_call (identifier) @function)
