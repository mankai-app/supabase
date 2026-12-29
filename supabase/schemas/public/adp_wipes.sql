-- Clears assumed destination defaults before creating objects.
-- Safe to load on a project that does not have those defaults.
alter default PRIVILEGES for role "postgres" in schema "public" revoke all on SEQUENCES from "anon";

alter default PRIVILEGES for role "postgres" in schema "public" revoke all on SEQUENCES from "authenticated";

alter default PRIVILEGES for role "postgres" in schema "public" revoke all on SEQUENCES from "service_role";

alter default PRIVILEGES for role "postgres" in schema "public" revoke all on FUNCTIONS from "anon";

alter default PRIVILEGES for role "postgres" in schema "public" revoke all on FUNCTIONS from "authenticated";

alter default PRIVILEGES for role "postgres" in schema "public" revoke all on FUNCTIONS from "service_role";

alter default PRIVILEGES for role "postgres" in schema "public" revoke all on TABLES from "anon";

alter default PRIVILEGES for role "postgres" in schema "public" revoke all on TABLES from "authenticated";

alter default PRIVILEGES for role "postgres" in schema "public" revoke all on TABLES from "service_role";
