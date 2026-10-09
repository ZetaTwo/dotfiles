source ~/.gef-2026.01.py
source ~/.gef-2026.01.py
add-auto-load-safe-path /usr/local/go/src/runtime/runtime-gdb.py

python
import os
if os.getenv('TMUX', False):
    gdb.execute('gef config context.redirect /dev/pts/2')
end
