comment on schema "public" is 'standard public schema';

revoke all on schema "public" from PUBLIC;

grant USAGE on schema "public" to PUBLIC;

revoke all on schema "public" from "anon";

grant USAGE on schema "public" to "anon";

revoke all on schema "public" from "authenticated";

grant USAGE on schema "public" to "authenticated";

revoke all on schema "public" from "pg_database_owner";

grant create, USAGE on schema "public" to "pg_database_owner";

revoke all on schema "public" from "postgres";

grant USAGE on schema "public" to "postgres";

revoke all on schema "public" from "service_role";

grant USAGE on schema "public" to "service_role";
