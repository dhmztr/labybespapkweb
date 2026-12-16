-- RBAC: kolumna role istnieje od 001_init.sql, ale bez ograniczeń — dało się
-- tam wpisać dowolny napis, a NULL przechodził. Backend czyta tę kolumnę przy
-- każdym żądaniu do /admin/*, więc jej wartości muszą być domknięte.

UPDATE users SET role = 'client' WHERE role IS NULL;

ALTER TABLE users ALTER COLUMN role SET DEFAULT 'client';
ALTER TABLE users ALTER COLUMN role SET NOT NULL;

ALTER TABLE users DROP CONSTRAINT IF EXISTS users_role_check;
ALTER TABLE users ADD CONSTRAINT users_role_check
    CHECK (role IN ('client', 'driver', 'admin'));

-- /admin/uzytkownicy filtruje po tej kolumnie dla każdego żądania.
CREATE INDEX IF NOT EXISTS idx_users_role ON users(role);

-- Nadanie uprawnień administratora jest operacją ręczną — rejestracja zawsze
-- tworzy konto z rolą 'client', więc nie da się przyznać sobie admina przez API:
--   UPDATE users SET role = 'admin' WHERE email = 'ty@przyklad.pl';
