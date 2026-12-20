-- GENERADO por tools/gen_menu_seed.py desde index.html. No editar a mano.
-- Actualiza productos y precios sin borrar nada; lo que ya no está en el menú queda inactivo.
begin;
insert into public.menu_items (id, cat, name, price, active) values
  ('p1', 'promos', 'Combo Pareja', 379, true),
  ('p2', 'promos', 'Combo Familiar', 749, true),
  ('p3', 'promos', 'Domingo de Barbacoa', 420, true),
  ('b1', 'boneless', 'Boneless 250 g', 159, true),
  ('b2', 'boneless', 'Boneless 500 g', 289, true),
  ('b3', 'boneless', 'Boneless 1 kg', 529, true),
  ('a1', 'alitas', 'Alitas 10 pz', 169, true),
  ('a2', 'alitas', 'Alitas 20 pz', 309, true),
  ('a3', 'alitas', 'Alitas 30 pz', 439, true),
  ('c1', 'costillas', 'Costillas BBQ (media)', 249, true),
  ('c2', 'costillas', 'Costillas BBQ (completa)', 429, true),
  ('h1', 'burgers', 'Hamburguesa Clásica', 149, true),
  ('h2', 'burgers', 'BBQ Bacon', 179, true),
  ('h3', 'burgers', 'Barbacheria Doble', 209, true),
  ('h4', 'burgers', 'Boneless Burger', 169, true),
  ('e1', 'entradas', 'Papas a la francesa', 69, true),
  ('e2', 'entradas', 'Papas gajo', 79, true),
  ('e3', 'entradas', 'Aros de cebolla', 89, true),
  ('e4', 'entradas', 'Dedos de queso', 109, true),
  ('e5', 'entradas', 'Papas Barbacheria', 129, true),
  ('d1', 'bebidas', 'Refresco', 39, true),
  ('d2', 'bebidas', 'Limonada natural', 49, true),
  ('d3', 'bebidas', 'Jarra de limonada', 119, true),
  ('d4', 'bebidas', 'Cerveza nacional', 55, true),
  ('d5', 'bebidas', 'Michelada', 85, true),
  ('d6', 'bebidas', 'Agua embotellada', 29, true),
  ('s1', 'postres', 'Brownie con helado', 99, true),
  ('s2', 'postres', 'Pay de queso', 85, true),
  ('s3', 'postres', 'Churros con cajeta', 79, true),
  ('s4', 'postres', 'Malteada', 89, true)
on conflict (id) do update set cat = excluded.cat, name = excluded.name, price = excluded.price, active = true;
update public.menu_items set active = false where id not in ('p1', 'p2', 'p3', 'b1', 'b2', 'b3', 'a1', 'a2', 'a3', 'c1', 'c2', 'h1', 'h2', 'h3', 'h4', 'e1', 'e2', 'e3', 'e4', 'e5', 'd1', 'd2', 'd3', 'd4', 'd5', 'd6', 's1', 's2', 's3', 's4');
insert into public.menu_extras (name, price) values
  ('Tocino extra', 25),
  ('Queso extra', 15),
  ('Jalapeños', 10)
on conflict (name) do update set price = excluded.price;
commit;
