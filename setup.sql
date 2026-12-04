begin;

create schema if not exists jkj_private;
revoke all on schema jkj_private from public, anon, authenticated;

create table if not exists jkj_private.admins (
  email text primary key,
  user_id uuid unique
);
create table if not exists jkj_private.employees (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  email text not null unique,
  user_id uuid unique
);
create table if not exists jkj_private.settings (
  id boolean primary key default true check (id),
  duration_minutes integer not null check (duration_minutes between 1 and 480)
);
insert into jkj_private.settings (duration_minutes) values (60) on conflict do nothing;

create table if not exists jkj_private.questions (
  id uuid primary key default gen_random_uuid(),
  position integer generated always as identity unique,
  english text not null,
  hindi text not null,
  options jsonb not null,
  active boolean not null default true
);
create table if not exists jkj_private.attempts (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null unique references jkj_private.employees(id),
  questions jsonb not null,
  answers jsonb not null default '{}'::jsonb,
  started_at timestamptz not null,
  deadline timestamptz not null,
  submitted_at timestamptz
);

alter table jkj_private.admins enable row level security;
alter table jkj_private.employees enable row level security;
alter table jkj_private.settings enable row level security;
alter table jkj_private.questions enable row level security;
alter table jkj_private.attempts enable row level security;

create or replace function public.jkj_portal(action text, payload jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  viewer uuid := auth.uid();
  employee jkj_private.employees%rowtype;
  attempt jkj_private.attempts%rowtype;
  verified_email text;
  answer_question jsonb;
  option_index integer;
  minutes integer;
  exam_questions jsonb;
  current_time_at_server timestamptz;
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
          'durationMinutes', (select duration_minutes from jkj_private.settings),
          'employees', coalesce((select jsonb_agg(jsonb_build_object(
            'id', e.id, 'name', e.name, 'email', e.email,
            'attemptId', a.id,
            'status', case when a.submitted_at is not null then 'submitted'
              when a.deadline <= clock_timestamp() then 'expired'
              when a.id is not null then 'in_progress' else 'not_started' end
          ) order by e.name, e.id) from jkj_private.employees e
          left join jkj_private.attempts a on a.employee_id = e.id), '[]'::jsonb),
          'questions', coalesce((select jsonb_agg(jsonb_build_object(
            'id', q.id, 'english', q.english, 'hindi', q.hindi
          ) order by q.position) from jkj_private.questions q where q.active), '[]'::jsonb)
        );
      when 'admin.addEmployee' then
        if coalesce(length(btrim(payload->>'name')), 0) not between 1 and 120
          or coalesce(length(btrim(payload->>'email')), 0) not between 3 and 254
          or btrim(payload->>'email') !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then
          raise sqlstate 'PT400' using message = 'Enter a name and a valid email address.';
        end if;
        insert into jkj_private.employees (name, email)
          values (btrim(payload->>'name'), lower(btrim(payload->>'email')))
          on conflict (email) do nothing;
        if not found then
          raise sqlstate 'PT409' using message = 'This employee email already exists.';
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
      when 'admin.addQuestion' then
        if coalesce(length(btrim(payload->>'english')), 0) not between 1 and 1000
          or coalesce(length(btrim(payload->>'hindi')), 0) not between 1 and 1000
          or jsonb_typeof(payload->'options') is distinct from 'array' then
          raise sqlstate 'PT400' using message = 'Enter both question translations and four options.';
        end if;
        if jsonb_array_length(payload->'options') <> 4 or exists (
          select 1 from jsonb_array_elements(payload->'options') as item
          where coalesce(length(btrim(item->>'english')), 0) not between 1 and 500
             or coalesce(length(btrim(item->>'hindi')), 0) not between 1 and 500
        ) then
          raise sqlstate 'PT400' using message = 'Enter four options in English and Hindi.';
        end if;
        insert into jkj_private.questions (english, hindi, options)
        select btrim(payload->>'english'), btrim(payload->>'hindi'),
          jsonb_agg(jsonb_build_object('english', btrim(item->>'english'), 'hindi', btrim(item->>'hindi'))
            order by ordinality)
        from jsonb_array_elements(payload->'options') with ordinality as options(item, ordinality);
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

  select * into employee from jkj_private.employees
    where user_id = viewer or (user_id is null and email = verified_email)
    order by (user_id = viewer) desc nulls last limit 1 for update;
  if not found then
    raise sqlstate 'PT403' using message = 'Ask your administrator to add this email to the employee roster.';
  end if;
  if employee.user_id is null then
    update jkj_private.employees set user_id = viewer where id = employee.id;
  end if;

  select * into attempt from jkj_private.attempts where employee_id = employee.id for update;
  current_time_at_server := clock_timestamp();
  select duration_minutes into minutes from jkj_private.settings;

  case action
    when 'exam.status' then null;
    when 'exam.start' then
      if attempt.id is null then
        select jsonb_agg(jsonb_build_object(
          'id', q.id, 'english', q.english, 'hindi', q.hindi, 'options', q.options
        ) order by q.position) into exam_questions from jkj_private.questions q where q.active;
        if exam_questions is null then
          raise sqlstate 'PT409' using message = 'No questions are available.';
        end if;
        current_time_at_server := clock_timestamp();
        insert into jkj_private.attempts (employee_id, questions, started_at, deadline)
          values (employee.id, exam_questions, current_time_at_server,
            current_time_at_server + make_interval(mins => minutes)) returning * into attempt;
      end if;
    when 'exam.answer', 'exam.submit' then
      if attempt.id is null then
        raise sqlstate 'PT409' using message = 'Start the exam first.';
      end if;
      if attempt.submitted_at is null and current_time_at_server < attempt.deadline then
        if action = 'exam.submit' then
          update jkj_private.attempts set submitted_at = current_time_at_server
            where id = attempt.id returning * into attempt;
        else
          select item into answer_question from jsonb_array_elements(attempt.questions) as item
            where item->>'id' = payload->>'questionId';
          if answer_question is null or coalesce(payload->>'option', '') !~ '^[0-3]$' then
            raise sqlstate 'PT400' using message = 'Choose a valid question and option.';
          end if;
          option_index := (payload->>'option')::integer;
          if answer_question->'options'->option_index is null then
            raise sqlstate 'PT400' using message = 'Choose a valid option.';
          end if;
          update jkj_private.attempts set answers = jsonb_set(
            answers, array[payload->>'questionId'], to_jsonb(option_index)
          ) where id = attempt.id returning * into attempt;
        end if;
      end if;
    else raise sqlstate 'PT400' using message = 'Unknown action.';
  end case;

  return jsonb_build_object(
    'name', employee.name, 'durationMinutes', minutes, 'serverTime', current_time_at_server,
    'attempt', case when attempt.id is null then null else jsonb_build_object(
      'questions', attempt.questions, 'answers', attempt.answers,
      'deadline', attempt.deadline,
      'status', case when attempt.submitted_at is not null then 'submitted'
        when current_time_at_server >= attempt.deadline then 'expired' else 'in_progress' end
    ) end
  );
end;
$function$;

revoke all on function public.jkj_portal(text, jsonb) from public, anon;
grant execute on function public.jkj_portal(text, jsonb) to authenticated;
notify pgrst, 'reload schema';

insert into jkj_private.questions (id, english, hindi, options)
select (item->>'id')::uuid, item->>'english', item->>'hindi', item->'options'
from jsonb_array_elements($jkj_seed$[{"id":"30000000-0000-4000-8000-000000000001","english":"You receive a lead for a customer interested in bridal jewellery. What should you do before the customer visits?","hindi":"आपको दुल्हन के आभूषणों में रुचि रखने वाले ग्राहक की जानकारी मिलती है। ग्राहक के आने से पहले क्या करना चाहिए?","options":[{"english":"Send pictures of the most expensive jewellery.","hindi":"सबसे महंगे आभूषणों की तस्वीरें भेजें।"},{"english":"Understand the wedding date, budget, preferences and people involved in the purchase.","hindi":"शादी की तारीख, बजट, पसंद और खरीद में शामिल लोगों की जानकारी लें।"},{"english":"Wait for the customer to call.","hindi":"ग्राहक के फोन का इंतजार करें।"},{"english":"Send the entire product catalogue.","hindi":"पूरा उत्पाद कैटलॉग भेजें।"}]},{"id":"30000000-0000-4000-8000-000000000002","english":"You meet a customer who says they are just exploring jewellery options. What is the smartest approach?","hindi":"ग्राहक कहता है कि वह अभी केवल आभूषणों के विकल्प देख रहा है। सबसे समझदारी वाला तरीका क्या है?","options":[{"english":"Immediately show high-value products.","hindi":"तुरंत महंगे उत्पाद दिखाएं।"},{"english":"Ask about their occasion, preferred style and approximate budget.","hindi":"अवसर, पसंदीदा डिजाइन और अनुमानित बजट पूछें।"},{"english":"Tell them to come back when they are ready.","hindi":"तैयार होने पर वापस आने को कहें।"},{"english":"Offer a discount immediately.","hindi":"तुरंत छूट दें।"}]},{"id":"30000000-0000-4000-8000-000000000003","english":"An employee has 10 customer enquiries but has followed up with only three. What does this indicate?","hindi":"कर्मचारी को 10 ग्राहकों की पूछताछ मिली, लेकिन उसने केवल तीन से फॉलो-अप किया। यह क्या दर्शाता है?","options":[{"english":"Good customer management.","hindi":"अच्छा ग्राहक प्रबंधन।"},{"english":"A possible lost sales opportunity due to weak follow-up discipline.","hindi":"कमजोर फॉलो-अप के कारण बिक्री के अवसर खोने की संभावना।"},{"english":"Customers are not interested.","hindi":"ग्राहकों की रुचि नहीं है।"},{"english":"Follow-up is unnecessary.","hindi":"फॉलो-अप जरूरी नहीं है।"}]},{"id":"30000000-0000-4000-8000-000000000004","english":"A customer visits the showroom after an appointment but the concerned salesperson is unavailable. What should another employee do?","hindi":"ग्राहक अपॉइंटमेंट लेकर शोरूम आता है, लेकिन संबंधित सेल्स कर्मचारी उपलब्ध नहीं है। दूसरे कर्मचारी को क्या करना चाहिए?","options":[{"english":"Ask the customer to wait until that employee returns.","hindi":"उस कर्मचारी के लौटने तक इंतजार करने को कहें।"},{"english":"Welcome the customer, understand their requirement and coordinate a proper handover.","hindi":"स्वागत करें, जरूरत समझें और उचित हैंडओवर सुनिश्चित करें।"},{"english":"Tell the customer to come another day.","hindi":"किसी और दिन आने को कहें।"},{"english":"Ignore the appointment.","hindi":"अपॉइंटमेंट को नजरअंदाज करें।"}]},{"id":"30000000-0000-4000-8000-000000000005","english":"Which customer is the most promising opportunity for relationship building?","hindi":"संबंध बनाने के लिए कौन-सा ग्राहक सबसे संभावनाशील है?","options":[{"english":"Only the customer making the largest purchase today.","hindi":"केवल आज सबसे बड़ी खरीद करने वाला ग्राहक।"},{"english":"A customer with a genuine requirement, potential future purchases and a willingness to build a relationship.","hindi":"वास्तविक जरूरत, भविष्य में खरीद की संभावना और संबंध बनाने की इच्छा वाला ग्राहक।"},{"english":"Only a customer asking for a discount.","hindi":"केवल छूट मांगने वाला ग्राहक।"},{"english":"Only a walk-in customer.","hindi":"केवल बिना अपॉइंटमेंट आने वाला ग्राहक।"}]},{"id":"30000000-0000-4000-8000-000000000006","english":"You receive a customer enquiry through WhatsApp. What is the best way to handle it?","hindi":"WhatsApp पर ग्राहक की पूछताछ मिलती है। इसे संभालने का सर्वोत्तम तरीका क्या है?","options":[{"english":"Send a generic catalogue.","hindi":"सामान्य कैटलॉग भेजें।"},{"english":"Respond promptly, understand the requirement and arrange the next interaction.","hindi":"जल्दी जवाब दें, जरूरत समझें और अगली बातचीत तय करें।"},{"english":"Wait until the customer sends another message.","hindi":"अगले संदेश का इंतजार करें।"},{"english":"Send repeated promotional messages.","hindi":"बार-बार प्रचार संदेश भेजें।"}]},{"id":"30000000-0000-4000-8000-000000000007","english":"A customer has visited the showroom twice but has not purchased anything. What should you do?","hindi":"ग्राहक दो बार शोरूम आया लेकिन खरीद नहीं की। क्या करना चाहिए?","options":[{"english":"Mark them as an unsuccessful customer.","hindi":"उसे असफल ग्राहक मानें।"},{"english":"Understand their unresolved concerns and offer relevant alternatives.","hindi":"उसकी अनसुलझी चिंताएं समझें और उपयुक्त विकल्प दें।"},{"english":"Stop contacting them.","hindi":"संपर्क बंद कर दें।"},{"english":"Offer the maximum possible discount.","hindi":"अधिकतम संभव छूट दें।"}]},{"id":"30000000-0000-4000-8000-000000000008","english":"Which activity is most likely to generate future business?","hindi":"कौन-सी गतिविधि भविष्य में व्यवसाय बढ़ाने की सबसे अधिक संभावना रखती है?","options":[{"english":"Waiting for walk-in customers.","hindi":"शोरूम में ग्राहकों के आने का इंतजार करना।"},{"english":"Maintaining a qualified prospect list and conducting meaningful follow-ups.","hindi":"संभावित ग्राहकों की उपयुक्त सूची रखना और सार्थक फॉलो-अप करना।"},{"english":"Sending promotional messages to everyone daily.","hindi":"सभी को रोज प्रचार संदेश भेजना।"},{"english":"Concentrating only on existing high-value customers.","hindi":"केवल मौजूदा बड़े ग्राहकों पर ध्यान देना।"}]},{"id":"30000000-0000-4000-8000-000000000009","english":"A customer says, \"I want something nice for my wife.\" What should you ask first?","hindi":"ग्राहक कहता है, “मुझे अपनी पत्नी के लिए कुछ अच्छा चाहिए।” पहले क्या पूछेंगे?","options":[{"english":"What is your maximum budget?","hindi":"आपका अधिकतम बजट क्या है?"},{"english":"Is there a particular occasion, style or type of jewellery she prefers?","hindi":"क्या कोई खास अवसर, डिजाइन या आभूषण का प्रकार है जो उन्हें पसंद है?"},{"english":"Do you want our most expensive collection?","hindi":"क्या आप हमारा सबसे महंगा कलेक्शन चाहते हैं?"},{"english":"Would you like to purchase today?","hindi":"क्या आज खरीदना चाहते हैं?"}]},{"id":"30000000-0000-4000-8000-000000000010","english":"A customer has a budget of ₹2 lakh but likes jewellery worth ₹3 lakh. What is the best response?","hindi":"ग्राहक का बजट ₹2 लाख है, लेकिन उसे ₹3 लाख का आभूषण पसंद है। सर्वोत्तम प्रतिक्रिया क्या है?","options":[{"english":"Pressure the customer to increase the budget.","hindi":"बजट बढ़ाने का दबाव डालें।"},{"english":"Understand what they like about the selected piece and show suitable alternatives within or near their budget.","hindi":"पसंद की वजह समझें और बजट के भीतर या आसपास उपयुक्त विकल्प दिखाएं।"},{"english":"Tell them they cannot afford the piece.","hindi":"कहें कि वह इसे खरीद नहीं सकता।"},{"english":"Immediately reduce the price.","hindi":"तुरंत कीमत घटा दें।"}]},{"id":"30000000-0000-4000-8000-000000000011","english":"A customer is buying an anniversary gift. Which question can uncover additional genuine requirements?","hindi":"ग्राहक सालगिरह का उपहार खरीद रहा है। कौन-सा सवाल अन्य वास्तविक जरूरतें जानने में मदद करेगा?","options":[{"english":"Do you have enough money?","hindi":"क्या आपके पास पर्याप्त पैसे हैं?"},{"english":"Are there other family occasions coming up for which you may also need jewellery?","hindi":"क्या परिवार में कोई और आगामी अवसर है जिसके लिए आभूषण चाहिए?"},{"english":"Why are you buying jewellery?","hindi":"आप आभूषण क्यों खरीद रहे हैं?"},{"english":"Would you like to buy two products instead of one?","hindi":"क्या एक की जगह दो उत्पाद खरीदेंगे?"}]},{"id":"30000000-0000-4000-8000-000000000012","english":"A customer says another jeweller is offering a lower price. What should you do?","hindi":"ग्राहक कहता है कि दूसरा ज्वेलर कम कीमत दे रहा है। क्या करेंगे?","options":[{"english":"Criticise the other jeweller.","hindi":"दूसरे ज्वेलर की आलोचना करें।"},{"english":"Understand what is included in the comparison and explain JKJ's product value and pricing transparently.","hindi":"तुलना में शामिल चीजें समझें और JKJ के उत्पाद का मूल्य व कीमत पारदर्शी तरीके से बताएं।"},{"english":"Immediately match the price.","hindi":"तुरंत वही कीमत दें।"},{"english":"End the conversation.","hindi":"बातचीत समाप्त करें।"}]},{"id":"30000000-0000-4000-8000-000000000013","english":"During a conversation, a customer repeatedly looks at diamond jewellery but asks about gold prices. What should you do?","hindi":"ग्राहक बार-बार हीरे के आभूषण देखता है लेकिन सोने की कीमत पूछता है। क्या करेंगे?","options":[{"english":"Show only gold jewellery.","hindi":"केवल सोने के आभूषण दिखाएं।"},{"english":"Explore whether they are comparing budgets, designs or investment priorities and clarify their actual preference.","hindi":"समझें कि वह बजट, डिजाइन या निवेश की प्राथमिकताओं की तुलना कर रहा है और वास्तविक पसंद स्पष्ट करें।"},{"english":"Assume they cannot afford diamonds.","hindi":"मान लें कि वह हीरे नहीं खरीद सकता।"},{"english":"Ignore the diamond interest.","hindi":"हीरे में उसकी रुचि को अनदेखा करें।"}]},{"id":"30000000-0000-4000-8000-000000000014","english":"Which question is most useful for understanding the decision-making process in a bridal purchase?","hindi":"दुल्हन के आभूषणों की खरीद में निर्णय प्रक्रिया समझने के लिए कौन-सा सवाल उपयोगी है?","options":[{"english":"Who is paying?","hindi":"पैसे कौन देगा?"},{"english":"Who will be involved in selecting and approving the jewellery?","hindi":"आभूषण चुनने और मंजूरी देने में कौन-कौन शामिल होगा?"},{"english":"Why are you buying so much?","hindi":"इतना ज्यादा क्यों खरीद रहे हैं?"},{"english":"Can you decide immediately?","hindi":"क्या तुरंत निर्णय ले सकते हैं?"}]},{"id":"30000000-0000-4000-8000-000000000015","english":"A customer is interested in a polki set but is concerned about its maintenance. What should you do?","hindi":"ग्राहक को पोल्की सेट पसंद है लेकिन उसकी देखभाल को लेकर चिंता है। क्या करेंगे?","options":[{"english":"Avoid discussing maintenance.","hindi":"देखभाल की चर्चा न करें।"},{"english":"Explain the relevant care requirements honestly and offer appropriate guidance.","hindi":"देखभाल की जरूरतें ईमानदारी से समझाएं और उचित मार्गदर्शन दें।"},{"english":"Say that no maintenance is ever needed.","hindi":"कहें कि कभी देखभाल की जरूरत नहीं होती।"},{"english":"Suggest buying something else without understanding the concern.","hindi":"चिंता समझे बिना दूसरा उत्पाद सुझाएं।"}]},{"id":"30000000-0000-4000-8000-000000000016","english":"A customer says, \"I will think about it.\" What is the smartest response?","hindi":"ग्राहक कहता है, “मैं सोचकर बताऊंगा।” सबसे समझदारी वाली प्रतिक्रिया क्या है?","options":[{"english":"Keep insisting on immediate payment.","hindi":"तुरंत भुगतान का आग्रह करते रहें।"},{"english":"Ask if there is any particular concern or information that would help them decide.","hindi":"पूछें कि कोई खास चिंता या जानकारी है जो निर्णय लेने में मदद करेगी।"},{"english":"End the conversation permanently.","hindi":"बातचीत हमेशा के लिए समाप्त करें।"},{"english":"Offer an unauthorised discount.","hindi":"बिना अनुमति छूट दें।"}]},{"id":"30000000-0000-4000-8000-000000000017","english":"What is the strongest sign that an employee understands a customer's real needs?","hindi":"कर्मचारी ग्राहक की वास्तविक जरूरत समझता है, इसका सबसे मजबूत संकेत क्या है?","options":[{"english":"They show the maximum number of products.","hindi":"अधिकतम उत्पाद दिखाता है।"},{"english":"They recommend relevant products based on the customer's occasion, budget, taste and preferences.","hindi":"अवसर, बजट, रुचि और पसंद के अनुसार उत्पाद सुझाता है।"},{"english":"They speak continuously.","hindi":"लगातार बोलता रहता है।"},{"english":"They recommend only their favourite designs.","hindi":"केवल अपने पसंदीदा डिजाइन सुझाता है।"}]},{"id":"30000000-0000-4000-8000-000000000018","english":"A customer has purchased a necklace but has not considered matching earrings. What is the best approach?","hindi":"ग्राहक ने हार खरीदा है लेकिन मैचिंग ईयररिंग्स पर विचार नहीं किया। सर्वोत्तम तरीका क्या है?","options":[{"english":"Force the customer to buy earrings.","hindi":"ईयररिंग्स खरीदने का दबाव डालें।"},{"english":"Show suitable matching options and explain how they complement the necklace.","hindi":"उपयुक्त मैचिंग विकल्प दिखाएं और बताएं कि वे हार के साथ कैसे अच्छे लगेंगे।"},{"english":"Ignore the opportunity.","hindi":"अवसर अनदेखा करें।"},{"english":"Add earrings to the bill without permission.","hindi":"बिना अनुमति ईयररिंग्स बिल में जोड़ दें।"}]},{"id":"30000000-0000-4000-8000-000000000019","english":"A customer comes to buy a gold chain for ₹80,000. During the conversation, you discover they also need a gift for their daughter's birthday. What should you do?","hindi":"ग्राहक ₹80,000 की सोने की चेन खरीदने आया है। बातचीत में पता चलता है कि बेटी के जन्मदिन का उपहार भी चाहिए। क्या करेंगे?","options":[{"english":"Complete only the chain sale.","hindi":"केवल चेन की बिक्री पूरी करें।"},{"english":"Understand the gift requirement and show relevant options within the customer's budget.","hindi":"उपहार की जरूरत समझें और बजट के अनुसार विकल्प दिखाएं।"},{"english":"Push a high-value diamond product.","hindi":"महंगा हीरे का उत्पाद खरीदने पर जोर दें।"},{"english":"Tell them to visit another day.","hindi":"किसी और दिन आने को कहें।"}]},{"id":"30000000-0000-4000-8000-000000000020","english":"An employee serves 10 customers and generates ₹10 lakh in sales. Another serves 15 customers and generates ₹12 lakh. Who has the higher average revenue per client?","hindi":"एक कर्मचारी 10 ग्राहकों से ₹10 लाख की बिक्री करता है। दूसरा 15 ग्राहकों से ₹12 लाख की बिक्री करता है। किसका प्रति ग्राहक औसत राजस्व अधिक है?","options":[{"english":"First employee.","hindi":"पहला कर्मचारी।"},{"english":"Second employee.","hindi":"दूसरा कर्मचारी।"},{"english":"Both have the same average.","hindi":"दोनों का समान।"},{"english":"Cannot be calculated.","hindi":"गणना संभव नहीं है।"}]},{"id":"30000000-0000-4000-8000-000000000021","english":"A customer is purchasing bridal jewellery. Which additional discussion is most relevant?","hindi":"ग्राहक दुल्हन के आभूषण खरीद रहा है। कौन-सी अतिरिक्त चर्चा सबसे प्रासंगिक है?","options":[{"english":"Whether they need coordinated pieces for other wedding functions or family members.","hindi":"अन्य शादी के कार्यक्रमों या परिवार के सदस्यों के लिए मैचिंग आभूषण चाहिए या नहीं।"},{"english":"Whether they want to purchase unrelated expensive products.","hindi":"असंबंधित महंगे उत्पाद खरीदना चाहते हैं या नहीं।"},{"english":"Whether they can borrow money.","hindi":"पैसे उधार ले सकते हैं या नहीं।"},{"english":"Whether they can purchase everything immediately.","hindi":"सब कुछ तुरंत खरीद सकते हैं या नहीं।"}]},{"id":"30000000-0000-4000-8000-000000000022","english":"A customer has selected a gold necklace. Which approach can increase the value of the transaction appropriately?","hindi":"ग्राहक ने सोने का हार चुना है। लेन-देन का मूल्य उचित तरीके से कैसे बढ़ाएं?","options":[{"english":"Show matching earrings, bangles or other relevant pieces based on their preferences.","hindi":"पसंद के अनुसार मैचिंग ईयररिंग्स, चूड़ियां या अन्य उपयुक्त आभूषण दिखाएं।"},{"english":"Insist on buying a complete set.","hindi":"पूरा सेट खरीदने पर जोर दें।"},{"english":"Add extra making charges.","hindi":"अतिरिक्त मेकिंग चार्ज जोड़ें।"},{"english":"Hide lower-priced options.","hindi":"कम कीमत वाले विकल्प छिपाएं।"}]},{"id":"30000000-0000-4000-8000-000000000023","english":"Two employees have the following monthly performance:","hindi":"- Employee A: 20 customers, ₹20 lakh sales.\n- Employee B: 10 customers, ₹15 lakh sales.\n\nWho has a higher average revenue per client?\nदो कर्मचारियों का मासिक प्रदर्शन: A — 20 ग्राहक, ₹20 लाख बिक्री; B — 10 ग्राहक, ₹15 लाख बिक्री। किसका प्रति ग्राहक औसत राजस्व अधिक है?","options":[{"english":"Employee A.","hindi":"कर्मचारी A।"},{"english":"Employee B.","hindi":"कर्मचारी B।"},{"english":"Both equal.","hindi":"दोनों समान।"},{"english":"Neither.","hindi":"कोई नहीं।"}]},{"id":"30000000-0000-4000-8000-000000000024","english":"A customer has a fixed budget of ₹1.5 lakh. How can an employee increase the value of the relationship without exceeding the budget?","hindi":"ग्राहक का निश्चित बजट ₹1.5 लाख है। बजट पार किए बिना संबंध का मूल्य कैसे बढ़ाएं?","options":[{"english":"Sell a product above the budget.","hindi":"बजट से महंगा उत्पाद बेचें।"},{"english":"Recommend the best combination of products within the budget and build a relationship for future purchases.","hindi":"बजट के भीतर सर्वोत्तम संयोजन सुझाएं और भविष्य की खरीद के लिए संबंध बनाएं।"},{"english":"Give an unnecessary discount.","hindi":"अनावश्यक छूट दें।"},{"english":"Refuse to show alternatives.","hindi":"विकल्प दिखाने से मना करें।"}]},{"id":"30000000-0000-4000-8000-000000000025","english":"A customer visits for silver jewellery but mentions that their wedding anniversary is next month. What is the best response?","hindi":"ग्राहक चांदी के आभूषण लेने आया है और बताता है कि अगले महीने शादी की सालगिरह है। क्या करेंगे?","options":[{"english":"Sell only silver.","hindi":"केवल चांदी बेचें।"},{"english":"Understand the upcoming occasion and offer to share relevant gold, diamond or other suitable options.","hindi":"आगामी अवसर समझें और सोने, हीरे या अन्य उपयुक्त विकल्प साझा करने की पेशकश करें।"},{"english":"Immediately show the most expensive bridal collection.","hindi":"तुरंत सबसे महंगा ब्राइडल कलेक्शन दिखाएं।"},{"english":"Ignore the information.","hindi":"जानकारी अनदेखी करें।"}]},{"id":"30000000-0000-4000-8000-000000000026","english":"Which employee is more likely to generate sustainable revenue per client?","hindi":"कौन-सा कर्मचारी प्रति ग्राहक टिकाऊ राजस्व बढ़ाने की अधिक संभावना रखता है?","options":[{"english":"One who sells one expensive item and never follows up.","hindi":"एक महंगा उत्पाद बेचकर कभी फॉलो-अप नहीं करता।"},{"english":"One who understands customer preferences, serves the current need and develops future purchase opportunities.","hindi":"पसंद समझता है, वर्तमान जरूरत पूरी करता है और भविष्य की खरीद के अवसर बनाता है।"},{"english":"One who gives discounts to everyone.","hindi":"सबको छूट देता है।"},{"english":"One who focuses only on new walk-in customers.","hindi":"केवल नए वॉक-इन ग्राहकों पर ध्यान देता है।"}]},{"id":"30000000-0000-4000-8000-000000000027","english":"An employee has high sales but a very low number of repeat customers. What should management investigate?","hindi":"कर्मचारी की बिक्री अधिक है लेकिन दोबारा आने वाले ग्राहक बहुत कम हैं। प्रबंधन को क्या जांचना चाहिए?","options":[{"english":"Only the employee's attendance.","hindi":"केवल उपस्थिति।"},{"english":"Customer experience, follow-up discipline, satisfaction and relationship management.","hindi":"ग्राहक अनुभव, फॉलो-अप, संतुष्टि और संबंध प्रबंधन।"},{"english":"The employee's age.","hindi":"कर्मचारी की उम्र।"},{"english":"The number of hours spent talking.","hindi":"बातचीत में बिताए घंटे।"}]},{"id":"30000000-0000-4000-8000-000000000028","english":"Which is the correct formula for average revenue per client?","hindi":"प्रति ग्राहक औसत राजस्व का सही सूत्र क्या है?","options":[{"english":"Total profit ÷ total employees.","hindi":"कुल लाभ ÷ कुल कर्मचारी।"},{"english":"Total sales revenue ÷ number of unique purchasing clients.","hindi":"कुल बिक्री राजस्व ÷ अलग-अलग खरीद करने वाले ग्राहकों की संख्या।"},{"english":"Total customers ÷ total sales.","hindi":"कुल ग्राहक ÷ कुल बिक्री।"},{"english":"Total discounts ÷ total revenue.","hindi":"कुल छूट ÷ कुल राजस्व।"}]},{"id":"30000000-0000-4000-8000-000000000029","english":"A customer wants traditional Rajasthani bridal jewellery. Which product category should you explore first?","hindi":"ग्राहक पारंपरिक राजस्थानी दुल्हन के आभूषण चाहता है। पहले कौन-सी श्रेणी देखें?","options":[{"english":"Silver everyday jewellery only.","hindi":"केवल रोज पहनने वाले चांदी के आभूषण।"},{"english":"Polki/Jadau and relevant traditional bridal collections.","hindi":"पोल्की/जड़ाऊ और संबंधित पारंपरिक ब्राइडल कलेक्शन।"},{"english":"Only modern diamond rings.","hindi":"केवल आधुनिक हीरे की अंगूठियां।"},{"english":"Only lightweight gold chains.","hindi":"केवल हल्की सोने की चेन।"}]},{"id":"30000000-0000-4000-8000-000000000030","english":"A young customer wants jewellery for daily office wear. What is the best approach?","hindi":"युवा ग्राहक रोज ऑफिस में पहनने के लिए आभूषण चाहता है। सर्वोत्तम तरीका क्या है?","options":[{"english":"Show only heavy bridal jewellery.","hindi":"केवल भारी ब्राइडल आभूषण दिखाएं।"},{"english":"Understand lifestyle and preferences, then suggest suitable lightweight gold, diamond or silver options.","hindi":"जीवनशैली और पसंद समझकर हल्के सोने, हीरे या चांदी के विकल्प सुझाएं।"},{"english":"Recommend the highest-priced item.","hindi":"सबसे महंगा उत्पाद सुझाएं।"},{"english":"Tell them to purchase later.","hindi":"बाद में खरीदने को कहें।"}]},{"id":"30000000-0000-4000-8000-000000000031","english":"A customer is purchasing a diamond ring for an engagement. What additional opportunity could be explored?","hindi":"ग्राहक सगाई के लिए हीरे की अंगूठी खरीद रहा है। कौन-सा अतिरिक्त अवसर तलाश सकते हैं?","options":[{"english":"Matching jewellery or future wedding requirements, if relevant.","hindi":"यदि प्रासंगिक हो तो मैचिंग आभूषण या शादी की भविष्य की जरूरतें।"},{"english":"Only silver utensils.","hindi":"केवल चांदी के बर्तन।"},{"english":"An unrelated high-value product.","hindi":"असंबंधित महंगा उत्पाद।"},{"english":"No further conversation.","hindi":"आगे कोई बातचीत नहीं।"}]},{"id":"30000000-0000-4000-8000-000000000032","english":"A customer says they prefer traditional designs but want something modern. What should you do?","hindi":"ग्राहक को पारंपरिक डिजाइन पसंद हैं लेकिन कुछ आधुनिक भी चाहिए। क्या करेंगे?","options":[{"english":"Tell them traditional and modern designs cannot be combined.","hindi":"कहें कि दोनों डिजाइन मिल नहीं सकते।"},{"english":"Show designs that combine heritage aesthetics with contemporary styling.","hindi":"पारंपरिक सुंदरता और आधुनिक शैली वाले डिजाइन दिखाएं।"},{"english":"Show only plain gold jewellery.","hindi":"केवल सादे सोने के आभूषण दिखाएं।"},{"english":"Reject the requirement.","hindi":"जरूरत अस्वीकार करें।"}]},{"id":"30000000-0000-4000-8000-000000000033","english":"A customer has an old polki necklace and is interested in something different. What should you explore?","hindi":"ग्राहक के पास पुराना पोल्की हार है और कुछ अलग चाहता है। क्या तलाशेंगे?","options":[{"english":"Only a silver product.","hindi":"केवल चांदी का उत्पाद।"},{"english":"Their interest in redesign, custom making or a suitable new purchase, subject to company policy.","hindi":"कंपनी नीति के अनुसार नया डिजाइन, कस्टम निर्माण या उपयुक्त नई खरीद में रुचि।"},{"english":"Immediate disposal of the old jewellery.","hindi":"पुराने आभूषण को तुरंत हटाना।"},{"english":"An unrelated product.","hindi":"असंबंधित उत्पाद।"}]},{"id":"30000000-0000-4000-8000-000000000034","english":"A customer buying gold jewellery mentions that they also collect silver gifts for family occasions. What should you do?","hindi":"सोने के आभूषण खरीदने वाला ग्राहक बताता है कि वह पारिवारिक अवसरों के लिए चांदी के उपहार भी लेता है। क्या करेंगे?","options":[{"english":"Ignore the information.","hindi":"जानकारी अनदेखी करें।"},{"english":"Explore suitable silver gifting options.","hindi":"उपयुक्त चांदी के उपहारों के विकल्प तलाशें।"},{"english":"Insist on diamond purchases.","hindi":"हीरे खरीदने पर जोर दें।"},{"english":"Tell them silver is not relevant.","hindi":"कहें कि चांदी प्रासंगिक नहीं है।"}]},{"id":"30000000-0000-4000-8000-000000000035","english":"Why should an employee understand the differences between gold, diamond and polki jewellery?","hindi":"सोने, हीरे और पोल्की के आभूषणों का अंतर समझना क्यों जरूरी है?","options":[{"english":"To sell only the most expensive category.","hindi":"केवल सबसे महंगी श्रेणी बेचने के लिए।"},{"english":"To recommend suitable products and explain their value accurately.","hindi":"उपयुक्त उत्पाद सुझाने और उनका मूल्य सही तरीके से समझाने के लिए।"},{"english":"To avoid customer questions.","hindi":"ग्राहक के सवालों से बचने के लिए।"},{"english":"To give every customer the same recommendation.","hindi":"हर ग्राहक को एक ही सुझाव देने के लिए।"}]},{"id":"30000000-0000-4000-8000-000000000036","english":"A customer likes two products: a diamond necklace and a polki necklace. What should you do?","hindi":"ग्राहक को हीरे और पोल्की के दो हार पसंद हैं। क्या करेंगे?","options":[{"english":"Push whichever is more expensive.","hindi":"जो ज्यादा महंगा हो उसे खरीदने पर जोर दें।"},{"english":"Understand the occasion, preferred aesthetics, budget and intended use before recommending.","hindi":"सुझाव देने से पहले अवसर, पसंद, बजट और उपयोग समझें।"},{"english":"Tell them to purchase both.","hindi":"दोनों खरीदने को कहें।"},{"english":"Recommend the product with the highest commission, if any.","hindi":"यदि कमीशन हो तो सबसे अधिक कमीशन वाला उत्पाद सुझाएं।"}]},{"id":"30000000-0000-4000-8000-000000000037","english":"A customer is looking for a meaningful wedding gift for their parents. What is the best sales approach?","hindi":"ग्राहक माता-पिता के लिए अर्थपूर्ण शादी का उपहार खोज रहा है। सर्वोत्तम तरीका क्या है?","options":[{"english":"Understand their preferences and occasion, then present suitable jewellery and gifting choices.","hindi":"पसंद और अवसर समझकर उपयुक्त आभूषण और उपहार दिखाएं।"},{"english":"Show only expensive bridal sets.","hindi":"केवल महंगे ब्राइडल सेट दिखाएं।"},{"english":"Sell the first available product.","hindi":"पहला उपलब्ध उत्पाद बेचें।"},{"english":"Ignore their emotional requirement.","hindi":"भावनात्मक जरूरत अनदेखी करें।"}]},{"id":"30000000-0000-4000-8000-000000000038","english":"A customer visits for a gold chain but says they are also considering a diamond pendant. What should you do?","hindi":"ग्राहक सोने की चेन लेने आया है लेकिन हीरे के पेंडेंट पर भी विचार कर रहा है। क्या करेंगे?","options":[{"english":"Show the pendant only if it is more expensive.","hindi":"पेंडेंट तभी दिखाएं जब ज्यादा महंगा हो।"},{"english":"Explore both requirements and explain appropriate combinations and options.","hindi":"दोनों जरूरतें समझें और उपयुक्त संयोजन व विकल्प बताएं।"},{"english":"Refuse to show diamonds.","hindi":"हीरे दिखाने से मना करें।"},{"english":"Immediately offer a discount.","hindi":"तुरंत छूट दें।"}]},{"id":"30000000-0000-4000-8000-000000000039","english":"A customer is interested in a custom-made jewellery piece. What is most important?","hindi":"ग्राहक अपनी पसंद से बनवाए जाने वाले आभूषण में रुचि रखता है। सबसे महत्वपूर्ण क्या है?","options":[{"english":"Promise any design and delivery date.","hindi":"किसी भी डिजाइन और डिलीवरी तारीख का वादा करें।"},{"english":"Understand the design, budget, specifications and timeline, then coordinate with the appropriate team.","hindi":"डिजाइन, बजट, विशेषताएं और समयसीमा समझकर संबंधित टीम से समन्वय करें।"},{"english":"Give an estimated price without checking.","hindi":"बिना जांच अनुमानित कीमत बताएं।"},{"english":"Avoid custom orders.","hindi":"कस्टम ऑर्डर से बचें।"}]},{"id":"30000000-0000-4000-8000-000000000040","english":"Which employee demonstrates the strongest portfolio-selling ability?","hindi":"कौन-सा कर्मचारी विभिन्न उत्पाद श्रेणियों की बिक्री में सबसे सक्षम है?","options":[{"english":"One who recommends the same category to every customer.","hindi":"हर ग्राहक को एक ही श्रेणी सुझाता है।"},{"english":"One who understands the complete portfolio and connects products to genuine customer needs.","hindi":"पूरे उत्पाद पोर्टफोलियो को समझता है और वास्तविक जरूरतों से जोड़ता है।"},{"english":"One who only knows gold prices.","hindi":"केवल सोने की कीमत जानता है।"},{"english":"One who sells whichever product is easiest.","hindi":"जो बेचना आसान हो वही बेचता है।"}]},{"id":"30000000-0000-4000-8000-000000000041","english":"A jewellery item sells for ₹1,00,000 and its total product cost is ₹80,000. What is the gross profit?","hindi":"एक आभूषण ₹1,00,000 में बिकता है और कुल लागत ₹80,000 है। सकल लाभ कितना है?","options":[{"english":"₹10,000","hindi":"₹10,000"},{"english":"₹15,000","hindi":"₹15,000"},{"english":"₹20,000","hindi":"₹20,000"},{"english":"₹25,000","hindi":"₹25,000"}]},{"id":"30000000-0000-4000-8000-000000000042","english":"Two employees generate the following sales:","hindi":"- Employee A: Sales ₹10 lakh, gross profit ₹1 lakh.\n- Employee B: Sales ₹8 lakh, gross profit ₹1.6 lakh.\n\nWho generates higher gross profit?\nकर्मचारी A की बिक्री ₹10 लाख, सकल लाभ ₹1 लाख है। कर्मचारी B की बिक्री ₹8 लाख, सकल लाभ ₹1.6 लाख है। किसका सकल लाभ अधिक है?","options":[{"english":"Employee A.","hindi":"कर्मचारी A।"},{"english":"Employee B.","hindi":"कर्मचारी B।"},{"english":"Both equal.","hindi":"दोनों समान।"},{"english":"Cannot be determined.","hindi":"निर्धारित नहीं कर सकते।"}]},{"id":"30000000-0000-4000-8000-000000000043","english":"An item has a cost of ₹90,000 and is sold for ₹1,00,000. What is its gross profit margin on selling price?","hindi":"उत्पाद की लागत ₹90,000 और बिक्री मूल्य ₹1,00,000 है। बिक्री मूल्य पर सकल लाभ मार्जिन कितना है?","options":[{"english":"5%","hindi":"5%"},{"english":"10%","hindi":"10%"},{"english":"11.11%","hindi":"11.11%"},{"english":"15%","hindi":"15%"}]},{"id":"30000000-0000-4000-8000-000000000044","english":"A customer asks for a ₹10,000 discount on a product with a gross profit of ₹15,000 before discount. What would happen to gross profit if the discount is approved and all other costs remain unchanged?","hindi":"ग्राहक ₹10,000 की छूट मांगता है। छूट से पहले सकल लाभ ₹15,000 है। छूट स्वीकृत होने और बाकी लागत समान रहने पर लाभ क्या होगा?","options":[{"english":"It increases to ₹20,000.","hindi":"₹20,000 हो जाएगा।"},{"english":"It reduces to ₹5,000.","hindi":"₹5,000 रह जाएगा।"},{"english":"It remains ₹15,000.","hindi":"₹15,000 रहेगा।"},{"english":"It becomes zero.","hindi":"शून्य हो जाएगा।"}]},{"id":"30000000-0000-4000-8000-000000000045","english":"An employee can sell a product with a gross profit of ₹25,000 or another product with a gross profit of ₹18,000. What should guide the recommendation?","hindi":"कर्मचारी एक उत्पाद पर ₹25,000 या दूसरे पर ₹18,000 सकल लाभ कमा सकता है। सुझाव किस आधार पर देना चाहिए?","options":[{"english":"Always sell the higher-profit product regardless of customer need.","hindi":"ग्राहक की जरूरत चाहे जो हो, अधिक लाभ वाला उत्पाद बेचें।"},{"english":"Recommend the product that best meets customer needs while understanding its commercial contribution.","hindi":"व्यावसायिक योगदान समझते हुए ग्राहक की जरूरत के लिए सर्वोत्तम उत्पाद सुझाएं।"},{"english":"Hide the lower-profit product.","hindi":"कम लाभ वाला उत्पाद छिपाएं।"},{"english":"Sell both without asking.","hindi":"बिना पूछे दोनों बेचें।"}]},{"id":"30000000-0000-4000-8000-000000000046","english":"Employee A sells 10 pieces with a gross profit of ₹5,000 per piece. Employee B sells 6 pieces with a gross profit of ₹9,000 per piece. Who generates more total gross profit?","hindi":"कर्मचारी A ने 10 उत्पाद बेचे, प्रति उत्पाद ₹5,000 सकल लाभ। B ने 6 उत्पाद बेचे, प्रति उत्पाद ₹9,000 सकल लाभ। कुल सकल लाभ किसका अधिक है?","options":[{"english":"Employee A.","hindi":"कर्मचारी A।"},{"english":"Employee B.","hindi":"कर्मचारी B।"},{"english":"Both equal.","hindi":"दोनों समान।"},{"english":"Neither.","hindi":"कोई नहीं।"}]},{"id":"30000000-0000-4000-8000-000000000047","english":"A customer asks for a discount that would bring the transaction below the approved minimum margin. What should an employee do?","hindi":"ग्राहक ऐसी छूट मांगता है जिससे मार्जिन स्वीकृत न्यूनतम सीमा से नीचे चला जाए। क्या करें?","options":[{"english":"Approve it to close the sale.","hindi":"बिक्री पूरी करने के लिए मंजूरी दें।"},{"english":"Explain the value, explore suitable alternatives and seek authorised approval if needed.","hindi":"उत्पाद का मूल्य समझाएं, विकल्प तलाशें और जरूरत पर अधिकृत मंजूरी लें।"},{"english":"Hide the discount in another bill.","hindi":"छूट दूसरे बिल में छिपाएं।"},{"english":"Reduce the product quality without informing the customer.","hindi":"बिना बताए गुणवत्ता घटाएं।"}]},{"id":"30000000-0000-4000-8000-000000000048","english":"Which is the best measure of an employee's commercial contribution?","hindi":"कर्मचारी के व्यावसायिक योगदान का सर्वोत्तम माप क्या है?","options":[{"english":"Total sales alone.","hindi":"केवल कुल बिक्री।"},{"english":"Gross profit contribution, customer retention and business generation considered together.","hindi":"सकल लाभ, ग्राहक बनाए रखना और व्यवसाय बढ़ाना, तीनों साथ।"},{"english":"Number of calls alone.","hindi":"केवल फोन कॉल की संख्या।"},{"english":"Number of products displayed.","hindi":"दिखाए गए उत्पादों की संख्या।"}]},{"id":"30000000-0000-4000-8000-000000000049","english":"A customer purchases a product worth ₹2 lakh, generating ₹30,000 gross profit. Another purchases ₹1.5 lakh, generating ₹45,000 gross profit. Which transaction has the higher gross profit margin?","hindi":"पहली खरीद ₹2 लाख की है और सकल लाभ ₹30,000 है। दूसरी ₹1.5 लाख की है और सकल लाभ ₹45,000 है। किसका सकल लाभ मार्जिन अधिक है?","options":[{"english":"First transaction.","hindi":"पहली खरीद।"},{"english":"Second transaction.","hindi":"दूसरी खरीद।"},{"english":"Both equal.","hindi":"दोनों समान।"},{"english":"Cannot be calculated.","hindi":"गणना संभव नहीं।"}]},{"id":"30000000-0000-4000-8000-000000000050","english":"An employee offers discounts to close every sale. What is the biggest commercial risk?","hindi":"कर्मचारी हर बिक्री पूरी करने के लिए छूट देता है। सबसे बड़ा व्यावसायिक जोखिम क्या है?","options":[{"english":"More customer enquiries.","hindi":"अधिक ग्राहक पूछताछ।"},{"english":"Reduced profitability and weakened pricing discipline.","hindi":"कम लाभप्रदता और कमजोर मूल्य निर्धारण अनुशासन।"},{"english":"Better product knowledge.","hindi":"बेहतर उत्पाद ज्ञान।"},{"english":"Higher stock accuracy.","hindi":"स्टॉक की अधिक सटीकता।"}]},{"id":"30000000-0000-4000-8000-000000000051","english":"Which situation represents the best commercial judgement?","hindi":"कौन-सी स्थिति सर्वोत्तम व्यावसायिक निर्णय दर्शाती है?","options":[{"english":"Sell the highest-value product irrespective of customer requirement.","hindi":"जरूरत की परवाह किए बिना सबसे महंगा उत्पाद बेचना।"},{"english":"Protect approved margins while delivering the right product and a satisfactory customer experience.","hindi":"सही उत्पाद और संतोषजनक अनुभव देते हुए स्वीकृत मार्जिन सुरक्षित रखना।"},{"english":"Give maximum discount to achieve sales targets.","hindi":"लक्ष्य पूरा करने के लिए अधिकतम छूट देना।"},{"english":"Avoid discussing price.","hindi":"कीमत पर चर्चा से बचना।"}]},{"id":"30000000-0000-4000-8000-000000000052","english":"A customer has a budget of ₹3 lakh. You can offer two combinations:","hindi":"- Option A: Sale ₹3 lakh, gross profit ₹30,000.\n- Option B: Sale ₹2.8 lakh, gross profit ₹42,000.\n\nWhich option generates more gross profit?\nग्राहक का बजट ₹3 लाख है। विकल्प A: बिक्री ₹3 लाख, सकल लाभ ₹30,000। विकल्प B: बिक्री ₹2.8 लाख, सकल लाभ ₹42,000। किसमें अधिक सकल लाभ है?","options":[{"english":"Option A.","hindi":"विकल्प A।"},{"english":"Option B.","hindi":"विकल्प B।"},{"english":"Both equal.","hindi":"दोनों समान।"},{"english":"Cannot be determined.","hindi":"निर्धारित नहीं कर सकते।"}]},{"id":"30000000-0000-4000-8000-000000000053","english":"A customer brings old gold jewellery and wants to exchange it for a new necklace. What should you do first?","hindi":"ग्राहक पुराना सोना लाकर नए हार से एक्सचेंज करना चाहता है। पहले क्या करें?","options":[{"english":"Immediately offer a purchase price.","hindi":"तुरंत खरीद मूल्य बताएं।"},{"english":"Explain the testing and valuation process and follow the authorised procedure.","hindi":"जांच और मूल्यांकन की प्रक्रिया समझाएं तथा अधिकृत प्रक्रिया अपनाएं।"},{"english":"Deduct an arbitrary amount.","hindi":"मनमानी कटौती करें।"},{"english":"Ask the customer to leave the jewellery.","hindi":"ग्राहक को आभूषण छोड़ने को कहें।"}]},{"id":"30000000-0000-4000-8000-000000000054","english":"A customer is hesitant to exchange old gold because they are emotionally attached to it. What should you do?","hindi":"ग्राहक भावनात्मक लगाव के कारण पुराना सोना एक्सचेंज करने में हिचकता है। क्या करें?","options":[{"english":"Pressure them to exchange it.","hindi":"एक्सचेंज का दबाव डालें।"},{"english":"Understand their concern and explain available options without pressure.","hindi":"चिंता समझें और बिना दबाव उपलब्ध विकल्प बताएं।"},{"english":"Tell them their old jewellery has no value.","hindi":"कहें कि पुराने आभूषण का कोई मूल्य नहीं है।"},{"english":"Immediately offer a new product.","hindi":"तुरंत नया उत्पाद पेश करें।"}]},{"id":"30000000-0000-4000-8000-000000000055","english":"Two employees assess the same old gold item and arrive at different values. What is the right action?","hindi":"दो कर्मचारी एक ही पुराने सोने का अलग-अलग मूल्यांकन करते हैं। सही कदम क्या है?","options":[{"english":"Use whichever value closes the transaction.","hindi":"जिस मूल्य से सौदा पूरा हो वही लें।"},{"english":"Recheck purity, weight, applicable deductions and approved valuation procedures.","hindi":"शुद्धता, वजन, लागू कटौती और स्वीकृत मूल्यांकन प्रक्रिया दोबारा जांचें।"},{"english":"Select the higher value automatically.","hindi":"अपने आप अधिक मूल्य चुनें।"},{"english":"Ignore the difference.","hindi":"अंतर अनदेखा करें।"}]},{"id":"30000000-0000-4000-8000-000000000056","english":"Why is transparent old-gold testing important?","hindi":"पुराने सोने की पारदर्शी जांच क्यों महत्वपूर्ण है?","options":[{"english":"It allows employees to offer any valuation.","hindi":"कर्मचारी कोई भी मूल्य बता सकते हैं।"},{"english":"It builds customer confidence and supports accurate transactions.","hindi":"ग्राहक का भरोसा बढ़ता है और लेन-देन सटीक होता है।"},{"english":"It eliminates the need for documentation.","hindi":"दस्तावेज की जरूरत समाप्त होती है।"},{"english":"It increases the customer's purchase automatically.","hindi":"ग्राहक की खरीद अपने आप बढ़ती है।"}]},{"id":"30000000-0000-4000-8000-000000000057","english":"A customer brings old gold worth ₹1,20,000 under the company's approved valuation. They want to purchase new jewellery worth ₹2,00,000. What is the additional amount payable, before other charges?","hindi":"कंपनी के स्वीकृत मूल्यांकन में पुराने सोने का मूल्य ₹1,20,000 है। नया आभूषण ₹2,00,000 का है। अन्य शुल्क से पहले अतिरिक्त भुगतान कितना है?","options":[{"english":"₹60,000","hindi":"₹60,000"},{"english":"₹70,000","hindi":"₹70,000"},{"english":"₹80,000","hindi":"₹80,000"},{"english":"₹90,000","hindi":"₹90,000"}]},{"id":"30000000-0000-4000-8000-000000000058","english":"A customer asks whether they should exchange old gold or sell it separately. What should you do?","hindi":"ग्राहक पूछता है कि पुराना सोना एक्सचेंज करे या अलग से बेचे। क्या करें?","options":[{"english":"Recommend exchange regardless of their needs.","hindi":"जरूरत की परवाह किए बिना एक्सचेंज सुझाएं।"},{"english":"Explain the available approved options, their applicable valuations and implications.","hindi":"स्वीकृत विकल्प, उनके लागू मूल्यांकन और प्रभाव समझाएं।"},{"english":"Hide the selling option.","hindi":"बेचने का विकल्प छिपाएं।"},{"english":"Make a promise about future gold prices.","hindi":"भविष्य की सोने की कीमत का वादा करें।"}]},{"id":"30000000-0000-4000-8000-000000000059","english":"Which employee demonstrates the strongest opportunity to generate profitable old-gold business?","hindi":"कौन-सा कर्मचारी पुराने सोने से लाभदायक व्यवसाय बनाने की सबसे अधिक क्षमता दिखाता है?","options":[{"english":"One who offers the lowest valuation without explanation.","hindi":"बिना समझाए सबसे कम मूल्य देता है।"},{"english":"One who builds trust, explains valuation clearly and identifies suitable new-purchase opportunities.","hindi":"भरोसा बनाता है, मूल्यांकन स्पष्ट करता है और उपयुक्त नई खरीद के अवसर पहचानता है।"},{"english":"One who pressures customers into exchange.","hindi":"एक्सचेंज का दबाव डालता है।"},{"english":"One who avoids discussing old gold.","hindi":"पुराने सोने की चर्चा से बचता है।"}]},{"id":"30000000-0000-4000-8000-000000000060","english":"A customer is interested in exchanging old gold but is not ready to buy today. What should you do?","hindi":"ग्राहक पुराने सोने के एक्सचेंज में रुचि रखता है लेकिन आज खरीदने को तैयार नहीं है। क्या करें?","options":[{"english":"Close the enquiry.","hindi":"पूछताछ बंद करें।"},{"english":"Record the customer's interest, explain the process and arrange an appropriate follow-up.","hindi":"रुचि दर्ज करें, प्रक्रिया समझाएं और उचित फॉलो-अप तय करें।"},{"english":"Insist on an immediate purchase.","hindi":"तुरंत खरीद पर जोर दें।"},{"english":"Ignore the customer.","hindi":"ग्राहक अनदेखा करें।"}]},{"id":"30000000-0000-4000-8000-000000000061","english":"A customer purchased bridal jewellery six months ago. What is the best way to maintain the relationship?","hindi":"ग्राहक ने छह महीने पहले दुल्हन के आभूषण खरीदे थे। संबंध बनाए रखने का सर्वोत्तम तरीका क्या है?","options":[{"english":"Contact them every day with offers.","hindi":"रोज ऑफर भेजें।"},{"english":"Maintain appropriate follow-up and check satisfaction, service needs and future requirements.","hindi":"उचित फॉलो-अप करें और संतुष्टि, सेवा व भविष्य की जरूरतें जानें।"},{"english":"Contact them only when there is a sale.","hindi":"केवल सेल के समय संपर्क करें।"},{"english":"Forget the customer after the transaction.","hindi":"बिक्री के बाद भूल जाएं।"}]},{"id":"30000000-0000-4000-8000-000000000062","english":"A satisfied customer compliments your service. What is the smartest next step?","hindi":"संतुष्ट ग्राहक आपकी सेवा की प्रशंसा करता है। अगला समझदारी वाला कदम क्या है?","options":[{"english":"Ask for a referral in an appropriate, natural way.","hindi":"उचित और सहज तरीके से रेफरल मांगें।"},{"english":"Immediately demand contact details of their friends.","hindi":"तुरंत दोस्तों के संपर्क विवरण मांगें।"},{"english":"End the interaction.","hindi":"बातचीत समाप्त करें।"},{"english":"Offer an unauthorised reward.","hindi":"बिना अनुमति इनाम दें।"}]},{"id":"30000000-0000-4000-8000-000000000063","english":"A customer complains about a repair delay. What is the best response?","hindi":"ग्राहक मरम्मत में देरी की शिकायत करता है। सर्वोत्तम प्रतिक्रिया क्या है?","options":[{"english":"Avoid the customer.","hindi":"ग्राहक से बचें।"},{"english":"Take ownership, check the actual status and communicate a realistic resolution.","hindi":"जिम्मेदारी लें, वास्तविक स्थिति जांचें और व्यावहारिक समाधान बताएं।"},{"english":"Blame the workshop.","hindi":"वर्कशॉप को दोष दें।"},{"english":"Promise delivery without verification.","hindi":"बिना जांच डिलीवरी का वादा करें।"}]},{"id":"30000000-0000-4000-8000-000000000064","english":"What is the most valuable customer database?","hindi":"सबसे मूल्यवान ग्राहक डेटाबेस कौन-सा है?","options":[{"english":"A list of phone numbers only.","hindi":"केवल फोन नंबरों की सूची।"},{"english":"A properly maintained record of preferences, occasions, purchases, interactions and follow-ups.","hindi":"पसंद, अवसर, खरीद, बातचीत और फॉलो-अप का व्यवस्थित रिकॉर्ड।"},{"english":"A list of customers who purchased expensive products.","hindi":"महंगे उत्पाद खरीदने वाले ग्राहकों की सूची।"},{"english":"A personal notebook that nobody else can access.","hindi":"निजी नोटबुक जिसे कोई और नहीं देख सकता।"}]},{"id":"30000000-0000-4000-8000-000000000065","english":"An employee has many first-time customers but very few repeat customers. What should they improve?","hindi":"कर्मचारी के नए ग्राहक बहुत हैं लेकिन दोबारा आने वाले कम हैं। क्या सुधारना चाहिए?","options":[{"english":"Only the number of products displayed.","hindi":"केवल दिखाए गए उत्पादों की संख्या।"},{"english":"Relationship management, service quality and post-sale follow-up.","hindi":"संबंध प्रबंधन, सेवा की गुणवत्ता और बिक्री के बाद फॉलो-अप।"},{"english":"Their working hours alone.","hindi":"केवल काम के घंटे।"},{"english":"Discounting on every purchase.","hindi":"हर खरीद पर छूट।"}]},{"id":"30000000-0000-4000-8000-000000000066","english":"A customer's daughter is getting married next year. How can this information create future business value?","hindi":"ग्राहक की बेटी की शादी अगले साल है। यह जानकारी भविष्य में व्यवसाय कैसे बढ़ा सकती है?","options":[{"english":"Ignore it until next year.","hindi":"अगले साल तक अनदेखा करें।"},{"english":"With the customer's permission, record the requirement and plan a relevant future interaction.","hindi":"ग्राहक की अनुमति से जरूरत दर्ज करें और भविष्य में उपयुक्त बातचीत की योजना बनाएं।"},{"english":"Immediately ask for an advance payment.","hindi":"तुरंत एडवांस मांगें।"},{"english":"Send daily promotional messages.","hindi":"रोज प्रचार संदेश भेजें।"}]},{"id":"30000000-0000-4000-8000-000000000067","english":"Which employee is most valuable over the long term?","hindi":"लंबे समय में कौन-सा कर्मचारी सबसे मूल्यवान है?","options":[{"english":"One who generates one large transaction.","hindi":"एक बड़ा लेन-देन करता है।"},{"english":"One who generates profitable sales, repeat customers, referrals and lasting relationships.","hindi":"लाभदायक बिक्री, दोबारा खरीद, रेफरल और लंबे संबंध बनाता है।"},{"english":"One who sells only to walk-in customers.","hindi":"केवल वॉक-इन ग्राहकों को बेचता है।"},{"english":"One who depends on discounts for conversions.","hindi":"बिक्री के लिए छूट पर निर्भर है।"}]},{"id":"30000000-0000-4000-8000-000000000068","english":"A customer is willing to pay more than the displayed price because they do not know the exact price. What should you do?","hindi":"ग्राहक सही कीमत नहीं जानता और प्रदर्शित कीमत से अधिक देने को तैयार है। क्या करें?","options":[{"english":"Charge more and keep the difference.","hindi":"अधिक राशि लें और अंतर अपने पास रखें।"},{"english":"Follow the approved pricing and billing process.","hindi":"स्वीकृत मूल्य निर्धारण और बिलिंग प्रक्रिया अपनाएं।"},{"english":"Ask for a personal payment.","hindi":"निजी भुगतान मांगें।"},{"english":"Avoid issuing a bill.","hindi":"बिल जारी न करें।"}]},{"id":"30000000-0000-4000-8000-000000000069","english":"Your colleague offers an unauthorised discount to close a sale. What should you do?","hindi":"सहकर्मी बिक्री पूरी करने के लिए बिना अनुमति छूट देता है। क्या करें?","options":[{"english":"Follow the same practice.","hindi":"वही तरीका अपनाएं।"},{"english":"Raise the concern through the appropriate management process.","hindi":"उचित प्रबंधन प्रक्रिया के माध्यम से चिंता उठाएं।"},{"english":"Ignore it if sales increase.","hindi":"बिक्री बढ़े तो अनदेखा करें।"},{"english":"Conceal the transaction.","hindi":"लेन-देन छिपाएं।"}]},{"id":"30000000-0000-4000-8000-000000000070","english":"A customer asks you to hide part of a transaction from the bill. What should you do?","hindi":"ग्राहक लेन-देन का कुछ हिस्सा बिल में न दिखाने को कहता है। क्या करें?","options":[{"english":"Agree to maintain the relationship.","hindi":"संबंध बनाए रखने के लिए सहमत हों।"},{"english":"Politely refuse and follow the company's billing and compliance procedures.","hindi":"विनम्रता से मना करें और कंपनी की बिलिंग व अनुपालन प्रक्रिया अपनाएं।"},{"english":"Ask for extra payment personally.","hindi":"निजी रूप से अतिरिक्त भुगतान मांगें।"},{"english":"Let another employee handle it.","hindi":"दूसरे कर्मचारी को सौंप दें।"}]},{"id":"30000000-0000-4000-8000-000000000071","english":"You discover that your sales report includes a transaction that was actually completed by another employee. What should you do?","hindi":"आपकी बिक्री रिपोर्ट में दूसरे कर्मचारी द्वारा पूरी की गई बिक्री शामिल है। क्या करें?","options":[{"english":"Keep the credit.","hindi":"श्रेय अपने पास रखें।"},{"english":"Correct the attribution and report accurate performance.","hindi":"श्रेय सही कर्मचारी को दें और सटीक प्रदर्शन रिपोर्ट करें।"},{"english":"Ignore it.","hindi":"अनदेखा करें।"},{"english":"Share the credit without informing anyone.","hindi":"बिना बताए श्रेय बांट लें।"}]},{"id":"30000000-0000-4000-8000-000000000072","english":"You have access to customer purchase information. What is your responsibility?","hindi":"आपके पास ग्राहक की खरीद संबंधी जानकारी है। आपकी जिम्मेदारी क्या है?","options":[{"english":"Use it for personal business.","hindi":"निजी व्यवसाय में उपयोग करें।"},{"english":"Protect it and use it only for authorised business purposes.","hindi":"सुरक्षित रखें और केवल अधिकृत व्यावसायिक उद्देश्यों के लिए उपयोग करें।"},{"english":"Share it with friends.","hindi":"दोस्तों से साझा करें।"},{"english":"Store it on an unsecured personal device.","hindi":"असुरक्षित निजी डिवाइस पर रखें।"}]},{"id":"30000000-0000-4000-8000-000000000073","english":"An employee meets their sales target but repeatedly violates company policies. How should management evaluate them?","hindi":"कर्मचारी बिक्री लक्ष्य पूरा करता है लेकिन बार-बार कंपनी नीति का उल्लंघन करता है। प्रबंधन कैसे मूल्यांकन करे?","options":[{"english":"Reward sales alone.","hindi":"केवल बिक्री के आधार पर पुरस्कार दें।"},{"english":"Consider both business results and compliance, integrity and conduct.","hindi":"व्यावसायिक परिणामों के साथ अनुपालन, ईमानदारी और आचरण देखें।"},{"english":"Ignore the violations.","hindi":"उल्लंघन अनदेखे करें।"},{"english":"Automatically promote them.","hindi":"अपने आप पदोन्नति दें।"}]},{"id":"30000000-0000-4000-8000-000000000074","english":"You notice an opportunity to improve sales follow-up, but it requires coordination with another department. What should you do?","hindi":"बिक्री फॉलो-अप सुधारने का अवसर दिखता है लेकिन दूसरे विभाग से समन्वय जरूरी है। क्या करें?","options":[{"english":"Ignore it because it is not your responsibility.","hindi":"अपनी जिम्मेदारी नहीं मानकर अनदेखा करें।"},{"english":"Communicate the opportunity and coordinate with the relevant team.","hindi":"अवसर की जानकारी दें और संबंधित टीम से समन्वय करें।"},{"english":"Blame the other department.","hindi":"दूसरे विभाग को दोष दें।"},{"english":"Make unauthorised changes.","hindi":"बिना अनुमति बदलाव करें।"}]},{"id":"30000000-0000-4000-8000-000000000075","english":"What is the strongest characteristic of a true profit-generating employee?","hindi":"वास्तविक लाभ उत्पन्न करने वाले कर्मचारी की सबसे मजबूत विशेषता क्या है?","options":[{"english":"High sales at any cost.","hindi":"किसी भी कीमत पर अधिक बिक्री।"},{"english":"Ability to create customer value, convert opportunities, protect margins, build relationships and act ethically.","hindi":"ग्राहक के लिए मूल्य बनाना, अवसरों को बिक्री में बदलना, मार्जिन सुरक्षित रखना, संबंध बनाना और नैतिक व्यवहार करना।"},{"english":"Selling only expensive jewellery.","hindi":"केवल महंगे आभूषण बेचना।"},{"english":"Offering the maximum discount to every customer.","hindi":"हर ग्राहक को अधिकतम छूट देना।"}]}]$jkj_seed$::jsonb)
  with ordinality as source(item, position)
order by position
on conflict (id) do nothing;

insert into jkj_private.admins (email)
values ('admin@jkj.com')
on conflict (email) do nothing;


alter table jkj_private.employees
  alter column email drop not null,
  add column if not exists employee_code text unique;

create table if not exists jkj_private.employee_sessions (
  token_hash bytea primary key,
  employee_id uuid not null references jkj_private.employees(id),
  expires_at timestamptz not null
);
create index if not exists employee_sessions_expiration on jkj_private.employee_sessions (expires_at);
create table if not exists jkj_private.employee_login_limits (
  employee_id uuid primary key references jkj_private.employees(id),
  window_start timestamptz not null,
  attempts integer not null
);
alter table jkj_private.employee_sessions enable row level security;
alter table jkj_private.employee_login_limits enable row level security;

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
          'durationMinutes', (select duration_minutes from jkj_private.settings),
          'employees', coalesce((select jsonb_agg(jsonb_build_object(
            'id', e.id, 'name', e.name, 'code', e.employee_code,
            'attemptId', a.id,
            'status', case when a.submitted_at is not null then 'submitted'
              when a.deadline <= clock_timestamp() then 'expired'
              when a.id is not null then 'in_progress' else 'not_started' end
          ) order by e.name, e.id) from jkj_private.employees e
          left join jkj_private.attempts a on a.employee_id = e.id), '[]'::jsonb),
          'questions', coalesce((select jsonb_agg(jsonb_build_object(
            'id', q.id, 'english', q.english, 'hindi', q.hindi
          ) order by q.position) from jkj_private.questions q where q.active), '[]'::jsonb)
        );
      when 'admin.addEmployee' then
        if coalesce(length(btrim(payload->>'name')), 0) not between 1 and 120
          or coalesce(upper(btrim(payload->>'code')), '') !~ '^[A-Z0-9-]{1,32}$' then
          raise sqlstate 'PT400' using message = 'Enter a name and a valid employee code.';
        end if;
        insert into jkj_private.employees (name, employee_code)
          values (btrim(payload->>'name'), upper(btrim(payload->>'code')))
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
      when 'admin.addQuestion' then
        if coalesce(length(btrim(payload->>'english')), 0) not between 1 and 1000
          or coalesce(length(btrim(payload->>'hindi')), 0) not between 1 and 1000
          or jsonb_typeof(payload->'options') is distinct from 'array' then
          raise sqlstate 'PT400' using message = 'Enter both question translations and four options.';
        end if;
        if jsonb_array_length(payload->'options') <> 4 or exists (
          select 1 from jsonb_array_elements(payload->'options') as item
          where coalesce(length(btrim(item->>'english')), 0) not between 1 and 500
             or coalesce(length(btrim(item->>'hindi')), 0) not between 1 and 500
        ) then
          raise sqlstate 'PT400' using message = 'Enter four options in English and Hindi.';
        end if;
        insert into jkj_private.questions (english, hindi, options)
        select btrim(payload->>'english'), btrim(payload->>'hindi'),
          jsonb_agg(jsonb_build_object('english', btrim(item->>'english'), 'hindi', btrim(item->>'hindi'))
            order by ordinality)
        from jsonb_array_elements(payload->'options') with ordinality as options(item, ordinality);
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

create or replace function public.jkj_employee_portal(
  action text, payload jsonb default '{}'::jsonb, session_token text default null
) returns jsonb
language plpgsql
security definer set search_path = ''
as $function$
declare
  employee jkj_private.employees%rowtype;
  attempt jkj_private.attempts%rowtype;
  answer_question jsonb;
  option_index integer;
  minutes integer;
  exam_questions jsonb;
  current_time_at_server timestamptz;
  login_attempts integer;
  token text;
  lookup_hash bytea;
begin
  if action = 'exam.login' then
    if coalesce(upper(btrim(payload->>'code')), '') !~ '^[A-Z0-9-]{1,32}$'
      or coalesce(length(payload->>'name'), 0) not between 1 and 120 then
      return '{}'::jsonb;
    end if;
    select * into employee from jkj_private.employees where employee_code = upper(btrim(payload->>'code'));
    if not found then return '{}'::jsonb; end if;
    current_time_at_server := clock_timestamp();
    insert into jkj_private.employee_login_limits as limits (employee_id, window_start, attempts)
      values (employee.id, current_time_at_server, 1)
      on conflict (employee_id) do update
      set window_start = case when limits.window_start <= current_time_at_server - interval '15 minutes'
                              then current_time_at_server else limits.window_start end,
          attempts = case when limits.window_start <= current_time_at_server - interval '15 minutes'
                          then 1 else least(9, limits.attempts + 1) end
      returning attempts into login_attempts;
    if login_attempts > 8 or
       lower(btrim(regexp_replace(employee.name, '[[:space:]]+', ' ', 'g'))) <>
       lower(btrim(regexp_replace(payload->>'name', '[[:space:]]+', ' ', 'g'))) then
      return '{}'::jsonb;
    end if;
    delete from jkj_private.employee_login_limits where employee_id = employee.id;
    delete from jkj_private.employee_sessions where expires_at <= current_time_at_server;
    token := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
    insert into jkj_private.employee_sessions (token_hash, employee_id, expires_at)
      values (sha256(convert_to(token, 'UTF8')), employee.id, current_time_at_server + interval '12 hours');
    return jsonb_build_object('token', token);
  end if;

  if coalesce(session_token, '') !~ '^[a-f0-9]{64}$' then
    raise sqlstate 'PT401' using message = 'Sign in to continue.';
  end if;
  lookup_hash := sha256(convert_to(session_token, 'UTF8'));
  if action = 'exam.logout' then
    delete from jkj_private.employee_sessions as sessions where sessions.token_hash = lookup_hash;
    return '{}'::jsonb;
  end if;
  select e.* into employee from jkj_private.employee_sessions as sessions
    join jkj_private.employees e on e.id = sessions.employee_id
    where sessions.token_hash = lookup_hash and sessions.expires_at > clock_timestamp()
    for update of e;
  if not found then raise sqlstate 'PT401' using message = 'Your session has expired. Sign in again.'; end if;

  select * into attempt from jkj_private.attempts where employee_id = employee.id for update;
  current_time_at_server := clock_timestamp();
  select duration_minutes into minutes from jkj_private.settings;

  case action
    when 'exam.status' then null;
    when 'exam.start' then
      if attempt.id is null then
        select jsonb_agg(jsonb_build_object(
          'id', q.id, 'english', q.english, 'hindi', q.hindi, 'options', q.options
        ) order by q.position) into exam_questions from jkj_private.questions q where q.active;
        if exam_questions is null then
          raise sqlstate 'PT409' using message = 'No questions are available.';
        end if;
        current_time_at_server := clock_timestamp();
        insert into jkj_private.attempts (employee_id, questions, started_at, deadline)
          values (employee.id, exam_questions, current_time_at_server,
            current_time_at_server + make_interval(mins => minutes)) returning * into attempt;
      end if;
    when 'exam.answer', 'exam.submit' then
      if attempt.id is null then
        raise sqlstate 'PT409' using message = 'Start the exam first.';
      end if;
      if attempt.submitted_at is null and current_time_at_server < attempt.deadline then
        if action = 'exam.submit' then
          update jkj_private.attempts set submitted_at = current_time_at_server
            where id = attempt.id returning * into attempt;
        else
          select item into answer_question from jsonb_array_elements(attempt.questions) as item
            where item->>'id' = payload->>'questionId';
          if answer_question is null or coalesce(payload->>'option', '') !~ '^[0-3]$' then
            raise sqlstate 'PT400' using message = 'Choose a valid question and option.';
          end if;
          option_index := (payload->>'option')::integer;
          if answer_question->'options'->option_index is null then
            raise sqlstate 'PT400' using message = 'Choose a valid option.';
          end if;
          update jkj_private.attempts set answers = jsonb_set(
            answers, array[payload->>'questionId'], to_jsonb(option_index)
          ) where id = attempt.id returning * into attempt;
        end if;
      end if;
    else raise sqlstate 'PT400' using message = 'Unknown action.';
  end case;

  return jsonb_build_object(
    'name', employee.name, 'durationMinutes', minutes, 'serverTime', current_time_at_server,
    'attempt', case when attempt.id is null then null else jsonb_build_object(
      'questions', attempt.questions, 'answers', attempt.answers,
      'deadline', attempt.deadline,
      'status', case when attempt.submitted_at is not null then 'submitted'
        when current_time_at_server >= attempt.deadline then 'expired' else 'in_progress' end
    ) end
  );
end;
$function$;


revoke all on function public.jkj_employee_portal(text, jsonb, text) from public;
grant execute on function public.jkj_employee_portal(text, jsonb, text) to anon, authenticated;
notify pgrst, 'reload schema';
commit;
