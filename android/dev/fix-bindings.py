#!/usr/bin/env python3
"""UniFFI 0.33 Kotlin reserved-name collisions, in every namespace's file. No wire symbols or Rust APIs change."""
from pathlib import Path
import sys
texts = {path: path.read_text() for path in map(Path, sys.argv[1:])}
total = lambda needle: sum(text.count(needle) for text in texts.values())
assert total('fun `close`()') == 2, 'Review UniFFI close collision after upgrading'
assert total('val `message`: kotlin.String') == 3, 'Review UniFFI error collision after upgrading'
for path, text in texts.items():
    # Backticked names are UniFFI's API fields; Throwable.message is not backticked.
    path.write_text(text.replace('fun `close`()', 'fun `shutdown`()').replace('`message`', '`detail`'))
