#!/usr/bin/env python3
"""Genera supabase/seed_menu.sql a partir de MENU y BURGER en index.html.

Así el servidor usa los mismos productos y precios que la app.
Ejecutar después de cambiar el menú:  python3 tools/gen_menu_seed.py
Luego copiar supabase/seed_menu.sql en Supabase → SQL Editor → Run.
"""
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
html = (ROOT / "index.html").read_text(encoding="utf-8")

menu_block = re.search(r"const MENU = \[(.*?)\n\];", html, re.S).group(1)
items = []
for line in menu_block.splitlines():
    m = re.search(r'\{id:"([^"]+)",cat:"([^"]+)",.*?name:"([^"]+)",.*?price:(\d+(?:\.\d+)?)', line)
    if m:
        items.append(m.groups())

burger = re.search(r"const BURGER=\[(.*?)\];", html).group(1)
extras = [(n, p) for n, p in re.findall(r'\["([^"]+)",(\d+(?:\.\d+)?)\]', burger) if float(p) > 0]

q = lambda s: "'" + s.replace("'", "''") + "'"
out = ["-- GENERADO por tools/gen_menu_seed.py desde index.html. No editar a mano.",
       "-- Actualiza productos y precios sin borrar nada; lo que ya no está en el menú queda inactivo.",
       "begin;",
       "insert into public.menu_items (id, cat, name, price, active) values"]
out.append(",\n".join(f"  ({q(i)}, {q(c)}, {q(n)}, {p}, true)" for i, c, n, p in items))
out.append("on conflict (id) do update set cat = excluded.cat, name = excluded.name, price = excluded.price, active = true;")
out.append("update public.menu_items set active = false where id not in (" + ", ".join(q(i[0]) for i in items) + ");")
out.append("insert into public.menu_extras (name, price) values")
out.append(",\n".join(f"  ({q(n)}, {p})" for n, p in extras))
out.append("on conflict (name) do update set price = excluded.price;")
out.append("commit;")

dest = ROOT / "supabase" / "seed_menu.sql"
dest.write_text("\n".join(out) + "\n", encoding="utf-8")
print(f"{dest.relative_to(ROOT)}: {len(items)} productos, {len(extras)} extras con costo")
