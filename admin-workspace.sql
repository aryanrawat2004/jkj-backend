begin;
alter table jkj_private.employees
  add column if not exists department text,
  add column if not exists joined_on date;

create or replace function public.jkj_portal(action text, payload jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  viewer uuid := auth.uid();
  attempt jkj_private.attempts%rowtype;
  verified_email text;
  minutes integer;
  joining_date date;
  question_options jsonb;
begin
  if viewer is null then
    raise sqlstate 'PT401' using message = 'Sign in to continue.';
  end if;

  select lower(email) into verified_email from auth.users where id = viewer and email_confirmed_at is not null;
  if verified_email is null then
    raise sqlstate 'PT403' using message = 'A verified email is required.';
  end if;

  if action like 'admin.%' then
    update jkj_private.admins set user_id = viewer where email = verified_email and user_id is null;
    if not exists (select 1 from jkj_private.admins where user_id = viewer and email = verified_email) then
      raise sqlstate 'PT403' using message = 'Administrator access is required.';
    end if;

    case action
      when 'admin.overview' then
        return jsonb_build_object(
          'questionEditing', true,
          'durationMinutes', (select duration_minutes from jkj_private.settings),
          'employees', coalesce((select jsonb_agg(jsonb_build_object(
            'id', e.id, 'name', e.name, 'code', e.employee_code, 'department', e.department, 'joinedOn', e.joined_on,
            'attemptId', a.id,
            'status', case when a.submitted_at is not null then 'submitted'
              when a.deadline <= clock_timestamp() then 'expired'
              when a.id is not null then 'in_progress' else 'not_started' end
          ) order by e.name, e.id) from jkj_private.employees e
          left join jkj_private.attempts a on a.employee_id = e.id), '[]'::jsonb),
          'questions', coalesce((select jsonb_agg(jsonb_build_object(
            'id', q.id, 'english', q.english, 'hindi', q.hindi, 'options', q.options
          ) order by q.position) from jkj_private.questions q where q.active), '[]'::jsonb)
        );
      when 'admin.addEmployee', 'admin.addEmployeeProfile' then
        if coalesce(length(btrim(payload->>'name')), 0) not between 1 and 120
          or coalesce(upper(btrim(payload->>'code')), '') !~ '^[A-Z0-9-]{1,32}$' then
          raise sqlstate 'PT400' using message = 'Enter a name and a valid employee code.';
        end if;
        if length(btrim(coalesce(payload->>'department', ''))) > 120 then
          raise sqlstate 'PT400' using message = 'Department must be at most 120 characters.';
        end if;
        if nullif(payload->>'joinedOn', '') is not null then
          if payload->>'joinedOn' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
            raise sqlstate 'PT400' using message = 'Enter a valid joining date.';
          end if;
          begin
            joining_date := (payload->>'joinedOn')::date;
          exception when datetime_field_overflow or invalid_datetime_format then
            raise sqlstate 'PT400' using message = 'Enter a valid joining date.';
          end;
        end if;
        insert into jkj_private.employees (name, employee_code, department, joined_on)
          values (btrim(payload->>'name'), upper(btrim(payload->>'code')),
            nullif(btrim(payload->>'department'), ''), joining_date)
          on conflict (employee_code) do nothing;
        if not found then
          raise sqlstate 'PT409' using message = 'This employee code already exists.';
        end if;
      when 'admin.setDuration' then
        if coalesce(payload->>'minutes', '') !~ '^[0-9]{1,3}$' then
          raise sqlstate 'PT400' using message = 'Enter a whole number of minutes from 1 to 480.';
        end if;
        minutes := (payload->>'minutes')::integer;
        if minutes not between 1 and 480 then
          raise sqlstate 'PT400' using message = 'Enter a whole number of minutes from 1 to 480.';
        end if;
        update jkj_private.settings set duration_minutes = minutes where id;
      when 'admin.addQuestion', 'admin.editQuestion' then
        if coalesce(length(btrim(payload->>'english')), 0) not between 1 and 1000
          or length(btrim(coalesce(payload->>'hindi', ''))) > 1000
          or jsonb_typeof(payload->'options') is distinct from 'array' then
          raise sqlstate 'PT400' using message = 'Enter an English question and four options.';
        end if;
        if jsonb_array_length(payload->'options') <> 4 or exists (
          select 1 from jsonb_array_elements(payload->'options') as item
          where coalesce(length(btrim(item->>'english')), 0) not between 1 and 500
             or length(btrim(coalesce(item->>'hindi', ''))) > 500
        ) then
          raise sqlstate 'PT400' using message = 'Enter four options in English. Hindi is optional.';
        end if;
        select jsonb_agg(jsonb_build_object(
          'english', btrim(item->>'english'), 'hindi', btrim(coalesce(item->>'hindi', ''))
        ) order by ordinality) into question_options
        from jsonb_array_elements(payload->'options') with ordinality as options(item, ordinality);
        if action = 'admin.addQuestion' then
          insert into jkj_private.questions (english, hindi, options)
          values (btrim(payload->>'english'), btrim(coalesce(payload->>'hindi', '')), question_options);
        else
          update jkj_private.questions
          set english = btrim(payload->>'english'), hindi = btrim(coalesce(payload->>'hindi', '')), options = question_options
          where id::text = payload->>'id' and active;
          if not found then
            raise sqlstate 'PT404' using message = 'That question is no longer active.';
          end if;
        end if;
      when 'admin.removeQuestion' then
        update jkj_private.questions set active = false where id::text = payload->>'id' and active;
        if not found then
          raise sqlstate 'PT404' using message = 'That question is no longer active.';
        end if;
      when 'admin.review' then
        select * into attempt from jkj_private.attempts where id::text = payload->>'id';
        if not found then
          raise sqlstate 'PT404' using message = 'Attempt not found.';
        end if;
        if attempt.submitted_at is null and attempt.deadline > clock_timestamp() then
          raise sqlstate 'PT409' using message = 'Answers are available once the exam ends.';
        end if;
        return jsonb_build_object('questions', attempt.questions, 'answers', attempt.answers,
          'submittedAt', attempt.submitted_at, 'deadline', attempt.deadline,
          'employee', (select name from jkj_private.employees where id = attempt.employee_id));
      else raise sqlstate 'PT400' using message = 'Unknown action.';
    end case;
    return '{}'::jsonb;
  end if;

  raise sqlstate 'PT403' using message = 'Use the employee sign-in.';
end;
$function$;


notify pgrst, 'reload schema';
commit;
