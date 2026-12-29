create or replace function public.fetch_manga_snapshots (keys jsonb)
  returns jsonb
  language sql
  stable
  set search_path to ''
  as $function$
  select
    private.fetch_manga_snapshots (keys);
$function$;

revoke all on function "public"."fetch_manga_snapshots" (jsonb) from PUBLIC, "anon", "service_role";

grant execute on function "public"."fetch_manga_snapshots" (jsonb) to "authenticated";

revoke all on function "public"."fetch_manga_snapshots" (jsonb) from "postgres";

grant execute on function "public"."fetch_manga_snapshots" (jsonb) to "postgres";
