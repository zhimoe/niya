import std/[json, strutils]
import ./types

proc validateAnswers*(questions, answers: JsonNode): seq[AskQuestionAnswer] =
  template invalid() = raise newException(ValueError, "Invalid question answers")
  if answers.isNil or answers.kind != JArray or answers.len != questions.len: invalid()
  for q in questions:
    var found = false
    for a in answers:
      if a.kind != JObject or a{"id"}.isNil or a["id"].kind != JString: invalid()
      if a{"id"}.getStr != q["id"].getStr: continue
      if found or (a.hasKey("cancelled") and a["cancelled"].kind != JBool) or
          (a.hasKey("customText") and a["customText"].kind != JString): invalid()
      found = true
      var answer = AskQuestionAnswer(id: q["id"].getStr, question: q["question"].getStr,
        cancelled: a{"cancelled"}.getBool, customText: a{"customText"}.getStr)
      if not answer.cancelled:
        if a.hasKey("selected"):
          if a["selected"].kind != JArray: invalid()
          for v in a["selected"]:
            var valid = false
            for opt in q["options"]:
              if opt["label"] == v: valid = true
            if not valid or v.getStr in answer.selected: invalid()
            answer.selected.add(v.getStr)
        if answer.customText.len > 0 and not q["allowOther"].getBool: invalid()
        let count = answer.selected.len + int(answer.customText.strip.len > 0)
        if count == 0 or (count > 1 and not q["multiSelect"].getBool): invalid()
      result.add(answer)
    if not found: invalid()
