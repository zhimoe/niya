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

proc parseAskQuestions*(args: JsonNode): seq[AskQuestionItem] =
  if args.isNil or args.kind != JObject:
    return @[]
  var qArr = args{"questions"}
  # Also allow single-question shorthand { question: "...", options: [...] }
  if qArr.isNil and args.hasKey("question"):
    qArr = newJArray()
    qArr.add(args)
  if qArr.isNil or qArr.kind != JArray:
    return @[]

  for idx, qnode in qArr.elems.pairs:
    if qnode.kind != JObject:
      continue
    let qText = qnode{"question"}.getStr("").strip()
    if qText.len == 0:
      continue
    var opts: seq[QuestionOption] = @[]
    if qnode.hasKey("options") and qnode["options"].kind == JArray:
      for optNode in qnode["options"].items:
        if optNode.kind == JString:
          let lbl = optNode.getStr().strip()
          if lbl.len > 0:
            opts.add(QuestionOption(label: lbl, description: ""))
        elif optNode.kind == JObject:
          let lbl = optNode{"label"}.getStr(optNode{"title"}.getStr("")).strip()
          let desc = optNode{"description"}.getStr("").strip()
          if lbl.len > 0:
            opts.add(QuestionOption(label: lbl, description: desc))
    result.add(AskQuestionItem(
      id: qnode{"id"}.getStr("q" & $(idx + 1)),
      header: qnode{"header"}.getStr(""),
      question: qText,
      options: opts,
      multiSelect: qnode{"multiSelect"}.getBool(qnode{"is_multi_select"}.getBool(false)),
      allowOther: qnode{"allowOther"}.getBool(true)
    ))
