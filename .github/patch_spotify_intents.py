import json
import os
import sys

meta_path = sys.argv[1]
template_path = sys.argv[2]

with open(meta_path, 'r', encoding='utf-8') as f:
    data = json.load(f)
with open(template_path, 'r', encoding='utf-8') as f:
    actions = json.load(f)

for key, entry in actions.items():
    data.setdefault('actions', {})[key] = entry

with open(meta_path, 'w', encoding='utf-8') as f:
    json.dump(data, f, ensure_ascii=False, separators=(',', ':'))

print('Added intents:', ', '.join(actions.keys()), 'total actions:', len(data.get('actions', {})))
