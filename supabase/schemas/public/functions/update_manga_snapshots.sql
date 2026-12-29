create or replace function public.update_manga_snapshots (snapshots jsonb)
  returns void
  language sql
  set search_path to ''
  as $function$
  select
    private.update_manga_snapshots (snapshots);
$function$;

revoke all on function "public"."update_manga_snapshots" (jsonb) from PUBLIC, "anon", "service_role";

grant execute on function "public"."update_manga_snapshots" (jsonb) to "authenticated";

revoke all on function "public"."update_manga_snapshots" (jsonb) from "postgres";

grant execute on function "public"."update_manga_snapshots" (jsonb) to "postgres";
