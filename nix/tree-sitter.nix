# The tree-sitter runtime and the grammars of src/highlight_languages.zig as one static library, for
# the port in blood/. Blood cannot embed a file, so the library also holds the highlight queries.
{
  lib,
  stdenv,
  # The packages of build.zig.zon, in directories that their hashes name.
  sources,
}:
let
  zon = builtins.readFile ../build.zig.zon;
  path =
    package:
    let
      entry = ".*\\.${package} = \\.\\{[^}]*\\.hash = \"([^\"]+)\".*";
    in
    "${sources}/${builtins.head (builtins.match entry zon)}";

  highlights = package: "${path package}/queries/highlights.scm";
  javascript = name: "${path "tree_sitter_javascript"}/queries/${name}.scm";
  grammar = package: {
    inherit package;
    directory = ".";
    queries = [ (highlights package) ];
  };
  # The same packages and queries, in the same order, as in src/highlight_languages.zig.
  languages = {
    bash = grammar "tree_sitter_bash";
    c = grammar "tree_sitter_c";
    cpp = grammar "tree_sitter_cpp" // {
      queries = [
        (highlights "tree_sitter_c")
        (highlights "tree_sitter_cpp")
      ];
    };
    css = grammar "tree_sitter_css";
    go = grammar "tree_sitter_go";
    html = grammar "tree_sitter_html";
    javascript = grammar "tree_sitter_javascript" // {
      queries = map javascript [
        "highlights"
        "highlights-jsx"
        "highlights-params"
      ];
    };
    json = grammar "tree_sitter_json";
    nix = grammar "tree_sitter_nix";
    python = grammar "tree_sitter_python";
    rust = grammar "tree_sitter_rust";
    toml = grammar "tree_sitter_toml";
    tsx = grammar "tree_sitter_typescript" // {
      directory = "tsx";
      queries = [
        (highlights "tree_sitter_typescript")
        (javascript "highlights-jsx")
        (javascript "highlights")
      ];
    };
    typescript = grammar "tree_sitter_typescript" // {
      directory = "typescript";
      queries = [
        (highlights "tree_sitter_typescript")
        (highlights "tree_sitter_javascript")
      ];
    };
    yaml = grammar "tree_sitter_yaml";
    zig = grammar "tree_sitter_zig";
  };
  packages = [
    "tree_sitter"
  ]
  ++ lib.unique (lib.mapAttrsToList (_: language: language.package) languages);

  runtime = "${path "tree_sitter"}/lib";
  table = builtins.toFile "highlight.c" ''
    #include <string.h>
    #include "tree_sitter/api.h"

    ${lib.concatStrings (
      lib.mapAttrsToList (name: language: ''
        const TSLanguage *tree_sitter_${name}(void);
        static const char query_${name}[] = {
        ${lib.concatMapStringsSep "\n, '\\n',\n" (query: "#embed \"${name}-${query}.scm\"") (
          lib.genList toString (lib.length language.queries)
        )}
        };
      '') languages
    )}
    static const struct {
      const char *name;
      const TSLanguage *(*grammar)(void);
      const char *query;
      uint32_t query_size;
    } languages[] = {
    ${
      lib.concatStrings (
        lib.mapAttrsToList (name: _: ''
          { "${name}", tree_sitter_${name}, query_${name}, sizeof(query_${name}) },
        '') languages
      )
    }};

    /* The grammar and the highlight query of a language, or NULL when there is none by that name. */
    const TSLanguage *mmv_language(const char *name, size_t size, const char **query,
                                   uint32_t *query_size) {
      for (size_t i = 0; i < sizeof(languages) / sizeof(languages[0]); i++) {
        if (strlen(languages[i].name) != size || memcmp(languages[i].name, name, size) != 0) continue;
        *query = languages[i].query;
        *query_size = languages[i].query_size;
        return languages[i].grammar();
      }
      return NULL;
    }
  '';
in
stdenv.mkDerivation {
  name = "mini-md-view-tree-sitter";
  dontUnpack = true;
  buildPhase = ''
    cc="$CC -c -std=c11"
    $cc -O2 -D_POSIX_C_SOURCE=200112L -D_DEFAULT_SOURCE -D_DARWIN_C_SOURCE \
      -I${runtime}/include -I${runtime}/src ${runtime}/src/lib.c -o runtime.o
    ${lib.concatStrings (
      lib.mapAttrsToList (name: language: ''
        source="${path language.package}/${language.directory}/src"
        for part in parser scanner; do
          if [ -e "$source/$part.c" ]; then
            $cc -Os -I"$source" "$source/$part.c" -o "${name}-$part.o"
          fi
        done
        ${lib.concatStrings (
          lib.imap0 (index: query: ''
            cp ${query} ${name}-${toString index}.scm
          '') language.queries
        )}
      '') languages
    )}
    $cc -Wno-c23-extensions -I${runtime}/include --embed-dir=. ${table} -o table.o
    $AR rcs libmini-md-view-tree-sitter.a *.o
  '';
  installPhase = ''
    install -Dm644 libmini-md-view-tree-sitter.a -t $out/lib
    ${lib.concatMapStrings (package: ''
      install -Dm644 ${path package}/LICENSE $out/share/licenses/${package}/LICENSE
    '') packages}
  '';
}
