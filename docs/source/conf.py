# -*- coding: utf-8 -*-
#
# Configuration file for the Sphinx documentation builder.
# https://www.sphinx-doc.org/en/master/usage/configuration.html

import os
import re
import sys

from pygments.lexers.shell import BashLexer, BashSessionLexer
from pygments.token import Name, Text

# Make the local Sphinx extensions under docs/source/_ext importable (the
# `knit-code` directive and the shorthand converter it builds on).
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "_ext"))

# -- Knit-aware highlighting ---------------------------------------------------
#
# Highlight Knit's own API --- the bare word `knit` and any `knit_*` function ---
# with the shell-builtin style (the same one Bash builtins such as `local` and
# `export` get), so calls like `knit_register` or `knit run` stand out in code
# blocks. The regex is anchored so it matches exactly `knit` or
# `knit_<identifier>` and never a lookalike such as `knitting` (a variable) or
# `knit-cypher-to-sql` (a separate binary).
#
# The `@` declaration shorthand (`@command`, `@job`, `@with_required`, ...) is a
# second face of the same API; it is reclassified to the decorator token so it
# stands out in its own accent (magenta) next to the purple `knit_*` builtins.

_KNIT_RE = re.compile(r"^knit(_[A-Za-z0-9_]+)?$")
_KNIT_SHORTHAND_RE = re.compile(r"^@[A-Za-z0-9_]+$")


def _knit_promote(tokens):
    """Reclassify Knit API words: `knit_*` to the shell-builtin token and the
    `@` shorthand to the decorator token, leaving strings and comments (where
    such names appear as prose) untouched."""
    for index, token, value in tokens:
        if token in Text or token in Name:
            if _KNIT_RE.match(value):
                token = Name.Builtin
            elif _KNIT_SHORTHAND_RE.match(value):
                token = Name.Decorator
        yield index, token, value


class KnitBashLexer(BashLexer):
    """BashLexer that renders the Knit API as shell builtins (code blocks)."""

    name = "KnitBash"
    aliases = ["bash"]

    def get_tokens_unprocessed(self, text):
        yield from _knit_promote(super().get_tokens_unprocessed(text))


class KnitBashSessionLexer(BashSessionLexer):
    """Bash session lexer that renders the Knit API as shell builtins (console
    blocks); its inner command lexer is the Knit-aware one above."""

    name = "KnitConsole"
    aliases = ["console"]
    _innerLexerCls = KnitBashLexer


# -- Project information ------------------------------------------------------

project = "Knit"
copyright = "2026, UChicago Argonne, LLC"
author = "Matthieu Dorier"

# -- General configuration ----------------------------------------------------

extensions = [
    "breathe",
    "sphinx_copybutton",
    "sphinx_design",
    "knit_code",
]

templates_path = ["_templates"]
# Stitch Guide recipe fragments (docs/source/stitch/recipes/) are heading-less
# and inlined into the generated per-category pages via `.. include::`; exclude
# them so Sphinx does not also build each as a standalone (orphan) document.
exclude_patterns = ["stitch/recipes/**"]

# -- sphinx-copybutton --------------------------------------------------------
#
# Console blocks (`code-block:: console`) use a "$ " prompt with command output
# interleaved. Strip the prompt on copy and, since the prompt is present, copy
# only the prompted command lines --- never the surrounding output
# (copybutton_only_copy_prompt_lines defaults to True). Multi-line commands are
# written with a trailing "\", so keep those continuation lines when copying.
# Code blocks without a prompt (e.g. `bash` snippets) are copied verbatim.
copybutton_prompt_text = r"\$ "
copybutton_prompt_is_regexp = True
copybutton_line_continuation_character = "\\"

pygments_style = 'knit-light'
pygments_dark_style = 'knit-dark'

# -- Options for HTML output --------------------------------------------------

html_theme = "sphinx_book_theme"
html_title = "Knit"
# Shown at the top of the sidebar (the table-of-contents column) and used as the
# browser-tab / favicon icon. Paths are relative to this conf.py.
html_logo = "_static/knit-logo-simple.svg"
html_favicon = "_static/knit-logo-simple.svg"
# The documentation is served under /docs of the knit.sh site (the landing page
# lives at the root); html_baseurl makes canonical links reflect that location.
html_baseurl = "https://knit.sh/docs/"
html_static_path = ["_static"]
# analytics.css/.js render a cookie-consent banner and load Google Analytics
# only after the visitor accepts; the theme's own google_analytics_id option is
# deliberately not used because it would load GA without that consent gate.
html_css_files = ["custom.css", "analytics.css"]
html_js_files = ["analytics.js"]

html_theme_options = {
    "repository_url": "https://github.com/knit-sh/knit",
    "use_repository_button": True,
    "use_issues_button": True,
    "home_page_in_toc": True,
    # sphinx-book-theme (via pydata-sphinx-theme) generates its own light/dark
    # code highlighting from these options and ignores the top-level
    # pygments_style / pygments_dark_style, so the styles must be set here too.
    "pygments_light_style": "knit-light",
    "pygments_dark_style": "knit-dark",
    # Keep the privacy policy reachable from every docs page (the landing page
    # links it from its own footer). The policy lives at the site root.
    "extra_footer": '<p><a href="/privacy.html">Privacy</a></p>',
}

# -- Breathe (Doxygen integration) --------------------------------------------
#
# Doxygen XML is generated by `make docs` into docs/doxygen/xml (see Doxyfile,
# OUTPUT_DIRECTORY = docs/doxygen, GENERATE_XML = YES). The path below is
# resolved relative to this conf.py so the build works regardless of the
# current working directory.

_here = os.path.dirname(os.path.realpath(__file__))

breathe_projects = {
    "knit": os.path.join(_here, "..", "doxygen", "xml"),
}
breathe_default_project = "knit"

# Knit is Bash, but the Doxyfile maps the .sh extension to the C parser
# (EXTENSION_MAPPING = sh=C), so breathe must render its symbols using the C
# domain rather than guessing from the file extension.
breathe_domain_by_extension = {
    "sh": "c",
}

# -- Setup --------------------------------------------------------------------


def _mark_home_page(app, pagename, templatename, context, doctree):
    # Expose an `is_home` flag to the templates. `_templates/layout.html` uses it
    # to drop the " — Knit" browser-tab suffix on the root document only (whose
    # own title is already "Knit"), while every other page keeps "<page> — Knit".
    context["is_home"] = pagename == app.config.root_doc


# -- API reference: disable smartquotes ---------------------------------------
#
# The Public/Private API pages are generated from Doxygen comments and are dense
# with CLI option names ("--name", "--dry-run", ...). Sphinx's smartquotes
# transform would rewrite every "--" into an en dash. Backticking each option in
# the comments does not fully help: Doxygen does not markdown-process a @param
# name, and it will not open a code span next to a quote, so those still leak.
# Disabling smartquotes for just these two auto-generated reference pages keeps
# every option literal, while the hand-written pages keep their curly quotes and
# em dashes. Genuine en/em dashes on these pages come from the Doxygen XML
# (normalized at build time), not from smartquotes, so nothing is lost.
from sphinx.transforms import SphinxTransform  # noqa: E402


class _DisableSmartQuotesOnAPI(SphinxTransform):
    # Run before SphinxSmartQuotes (priority 750).
    default_priority = 500
    _DOCS = {"api/public", "api/private"}

    def apply(self, **kwargs):
        if self.env.docname in self._DOCS:
            self.document.settings.smart_quotes = False


def setup(app):
    # Override the built-in `bash` and `console` lexers with the Knit-aware
    # variants so `knit` / `knit_*` are highlighted as shell builtins everywhere.
    app.add_lexer("bash", KnitBashLexer)
    app.add_lexer("console", KnitBashSessionLexer)
    app.add_transform(_DisableSmartQuotesOnAPI)
    app.connect("html-page-context", _mark_home_page)
