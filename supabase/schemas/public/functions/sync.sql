create or replace function public.sync (request jsonb)
  returns jsonb
  language sql
  set search_path to ''
  as $function$
  select
    private.sync (request);
$function$;

revoke all on function "public"."sync" (jsonb) from PUBLIC, "anon", "service_role";

grant execute on function "public"."sync" (jsonb) to "authenticated";

revoke all on function "public"."sync" (jsonb) from "postgres";

grant execute on function "public"."sync" (jsonb) to "postgres";
