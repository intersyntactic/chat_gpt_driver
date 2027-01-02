import 'package:is_driver_vocabulary/is_driver_vocabulary.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show DriverName;
import 'package:is_model_driver_loop/is_model_driver_loop.dart';

import 'chat_gpt_plans.dart';

/// The one driver this program serves. It asks only ChatGPT plans, so it
/// never takes a call allowed to another model driver.
final chatGptDriver = ModelDriver.declared(
  DriverName.parse('chat-gpt-driver')!,
)!;

/// Asks through [plans], for the loop that takes [chatGptDriver]'s calls.
/// It never takes text back: a call is sent again only before OpenAI has
/// answered with any.
AsksTheModel asksThrough(ChatGptPlans plans) =>
    (
      account,
      model,
      systemPrompt,
      request, {
      required effort,
      required onText,
      required onTextRetracted,
    }) => plans.ask(
      account,
      model,
      systemPrompt,
      request,
      effort: effort,
      report: onText,
    );
