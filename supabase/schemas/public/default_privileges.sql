alter default PRIVILEGES for role "postgres" in schema "public" grant
select
, update, USAGE on SEQUENCES to "anon";

alter default PRIVILEGES for role "postgres" in schema "public" grant
select
, update, USAGE on SEQUENCES to "authenticated";

alter default PRIVILEGES for role "postgres" in schema "public" grant
select
, update, USAGE on SEQUENCES to "service_role";

alter default PRIVILEGES for role "postgres" in schema "public" revoke all on FUNCTIONS from PUBLIC;

alter default PRIVILEGES for role "postgres" in schema "public" grant execute on FUNCTIONS to "anon";

alter default PRIVILEGES for role "postgres" in schema "public" grant execute on FUNCTIONS to "authenticated";

alter default PRIVILEGES for role "postgres" in schema "public" grant execute on FUNCTIONS to "service_role";

alter default PRIVILEGES for role "postgres" in schema "public" grant delete, insert, MAINTAIN, references,
select
, trigger, truncate, update on TABLES to "anon";

alter default PRIVILEGES for role "postgres" in schema "public" grant delete, insert, MAINTAIN, references,
select
, trigger, truncate, update on TABLES to "authenticated";

alter default PRIVILEGES for role "postgres" in schema "public" grant delete, insert, MAINTAIN, references,
select
, trigger, truncate, update on TABLES to "service_role";
