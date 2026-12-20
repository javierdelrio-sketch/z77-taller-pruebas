# Z77 Taller · entorno de pruebas

- `index.html`: app del taller (entra con email y contraseña).
- `cliente.html`: página pública del cliente. Con `?m=<enlace>` muestra el estado de su moto; sin nada, sirve para pedir cita.
- `config.js`: dirección del proyecto de Supabase y su clave pública (publishable). La clave secreta no va nunca aquí.
- `supabase/z77_supabase.sql`: tablas, permisos y funciones. Se pega en SQL Editor de Supabase.

Los datos viven en Supabase y están protegidos por RLS: sin cuenta del equipo no se lee nada.
