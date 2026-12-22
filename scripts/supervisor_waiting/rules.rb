# frozen_string_literal: true

require 'date'

class SupervisorWaiting
  # The Ruby-only reading of a turn: does the agent's last message leave the
  # next step to the user? It works sentence by sentence and errs toward "no": a
  # missed wait costs a reminder, a false one interrupts somebody. Conditions
  # and offers ("if you want", "feel free") never count. English only.
  #
  # A direct question ("May I merge it?") is read apart from that, by .questions,
  # and is not returned by .wait. There it is the other way round: in doubt it is a
  # question, since a false one costs two wakes and a lost one costs the answer.
  #
  # Known misses, on purpose: steps the user must do with no request to report
  # ("You will need to restart the server."), offers of more work, also as a question
  # ("Do you want me to add tests?"), conditional requests ("paste the error if
  # it fails"), "let me know when you are ready", and anything not in English.
  module Rules
    WINDOW = 12 # sentences, counted from the end
    WORDS = '(?:answers?|reply|response|input|approval|decision|confirmation|go-ahead|results?|output|report|review|' \
            'sign-?off|word|update|feedback|call|choice|pick)'
    DONE = '(?:once|when|after|until|till|as soon as) you(?! (?:want|need|ask|like|wish|decide to|give me a (?:new )?task)\b)'
    GO_ON = '(?:continue|proceed|resume|pick|carry on|start|finish|move|take|merge|deploy|go|run|push|apply|wait|do|cut|publish|release|rebase|update|fix|open|close|write|build|check)'
    LEAD = '(?:(?:please|then|now|next|finally|first|and|ok|okay|also|can you|could you|would you|after that|' \
           '(?:when|once) (?:it|that) (?:finishes|completes|is done|\'s done)),?\s+)*'
    REPORTED = '(?:output|results?|logs?|errors?|it|that|what|whatever|here|back)'

    # Any of these turns a sentence into an offer, a condition or old news.
    VETO = /\b(?:#{[ 'if', 'unless', 'in case', 'otherwise', 'optional(?:ly)?', 'feel free', 'you (?:can|could|may)', 'may', 'might', 'spent',
                     'anything else', 'no longer', 'no need', 'not (?:waiting|blocked)', 'nothing', 'no action', 'without waiting',
                     'no rush', 'whenever', 'get a chance', 'at some point', 'later', 'eventually',
                     "(?:don't|doesn't|do not|does not|didn't|won't) (?:need|have to|require)",
                     '(?:was|were|been) (?:waiting|blocked|paused)' ].join('|')})\b/i
    SOFT = /\bwhat you think\b|\bhow (?:it|that|this) (?:looks|feels)\b|\bhow you (?:like|feel)\b|\bany (?:questions|feedback|issues|problems|thoughts)\b|\b(?:next|else)\b/i
    ELSEWHERE = /\b(?:into|with (?:the|your)|to (?:the|your)|in (?:the|your) (?:ticket|issue|doc|docs|pr|channel))\b/i

    STATED = [
      /\b(?:wait|waiting|standing by|holding|hold|paused|blocked) (?:here )?(?:for|on|until|till) (?:you\b|your #{WORDS}\b)/i,
      /\b(?:wait|waiting|standing by) (?:here )?(?:for|on) .{1,40} from you\b/i,
      /\bi(?:'ll| will| can)(?: then)? #{GO_ON}\b.{0,80}?\b#{DONE}\b/i,
      /\b#{DONE}\b.{1,80}?\bi(?:'ll| will| can)(?: then)? #{GO_ON}\b/i,
      /\bi (?:can't|cannot|can not|won't) (?:#{GO_ON}|get further)\b.{0,60}?\b(?:until|without) you/i,
      /\bi (?:still )?need\b.{1,60}\bfrom you\b/i,
      /\b(?:your turn|over to you)\b/i
    ].freeze
    NEEDS = /\bneeds? (?:you to|your #{WORDS})\b/i
    # "The function needs your input to be sorted": how code works, or old news.
    NEEDS_NOT = /\balready\b|\bonly\ once\b|\byour\ (?:input|output|results?|report|word|call|update)\ to\ be\b|
                 \b(?:function|method|class|parser|handler|endpoint|query|regex|helper|component)\ needs?\b/ix
    # A clause that describes a program rather than asks.
    DESCRIBES = /,? (?:which|as) (?:the |a )?(?:\w+ )?(?:tests?|simulates?|designed|intended|expected)\b/i
    CODE_TALK = /\bas (?:json|xml|csv|html|an? \w+)\b|\b(?:in|from) the (?:\w+ )?(?:handler|controller|callback|function|method|response|tests?|code)\b/i
    REPORT_NOW = [
      /\A#{LEAD}(?:paste|send|share|post)\b.*\b(?:me|#{REPORTED})\b/i,
      /\A#{LEAD}(?:reply with|give me|tell me)\b.*\b(?:what|when|once|which|whether|how many|where|the|your)\b/i,
      /\A#{LEAD}let me know (?:when|once) (?:you've|you have|you're done|you are done|it's|it is|it has|it finishes|that's|that is|done|finished|the .{1,30} (?:is|has|are|finishes))\b/i
    ].freeze
    ACTIONS = '(?:run|rerun|execute|restart|approve|merge|install|reinstall|log ?in|sign in|reboot|enter|scan|export|connect|authorize|' \
              'reload|visit|open|click|check|verify|confirm|test|try|start|go to|copy|set|add|create)'
    ACTION = /\A#{LEAD}#{ACTIONS}\b(?!:)/i
    LOOK = /\A#{LEAD}(?:open|click|check|test|try|verify|visit)\b/i
    REPORT = /\b(?:tell me|let me know|report back|reply|get back to me|(?:paste|send|share|show) (?:me|back|the|its?|what|your|whatever)\b)/i
    QUESTIONS = [
      /\b(?:which|what|where|who|when|how)\b.*\b(?:should i|shall i|do you want|do you prefer|would you prefer|(?:is|are) your|does your|do you use)\b/i,
      /\b(?:should|shall|can|may) i (?:go ahead|proceed|continue)\b/i,
      /\bdo you want me to (?:go ahead|proceed|continue)\b/i,
      /\b(?:ok|okay|good|ready|safe|fine) (?:for me )?to (?:go ahead|proceed|continue)\b/i,
      /\bdo you (?:approve|confirm)\b/i,
      /\A#{LEAD}(?:can|could|would) you (?:please )?(?:confirm|approve|run|paste|send|share|check|tell me)\b/i,
      /\Ad(?:id|oes) (?:it|that|the \w+(?: \w+)?) (?:work|pass|fail|finish|succeed|print|show)\b/i
    ].freeze
    ASIDE = /\b(?:also|too|as well|while i'm|next|else|more|think|work on)\b/i

    # A question that only the user can answer. "Do you want" and its like are one
    # only with a choice between named things; alone they are an offer.
    CHOICE = /\bor\b(?! (?:two|so|something|anything|similar|more)\b)/i
    MAY_WANT = /\b(?:do you want|would you like|want me to)\b/i
    DIRECT = [
      /(?<!how )(?<!why )\b(?:may|can|could|should|shall) (?:i|we)\b/i,
      /\b(?:which|what|where|who|when|how)\b.*\b(?:should|shall) (?:i|we)\b/i,
      /\b(?:which|what|where|who|when|how)\b.*\b(?:do you want|do you prefer|would you prefer|(?:is|are) your|does your|do you use)\b/i,
      /(?<!how )(?<!why )\bshould (?:the|this|that|these|those|it)\b/i,
      /\bis it (?:ok|okay|fine|safe|alright|all right) (?:for me )?to\b/i,
      /\b(?:do you prefer|would you prefer|would you rather)\b/i,
      /\bdo you want me to (?:go ahead|proceed|continue)\b/i,
      /\b(?:ok|okay|good|ready|safe|fine|alright) (?:for me )?(?:to (?:go ahead|proceed|continue)|if (?:i|we))\b/i,
      /\b(?:do|can|could|would|will) you (?:please )?(?:approve|confirm)\b(?! (?:the|that|it|this)\b.*\b(?:loads?|works?|runs?|shows?|prints?)\b)/i
    ].freeze
    # Also asked for effect: "Which query was it? It was the join."
    LOOSE = /(?:\A|[:;,.] )(?:and |so |but )?which\b/i
    TOLD = /\A(?:(?:it|that|they) (?:was|were)\b|clearly\b|(?:one|two|three|four|five|\d+) (?:in|of|from)\b)/i
    OWED = /\b(?:need|needs|awaiting|waiting (?:for|on)) your #{WORDS}\b|\byour (?:call|decision|choice|pick)\s*:/i
    EXTRA = /\b(?:(?:anything|something|what) else|while i'm|work on|do next|help(?: you)?(?: with)?)\b/i
    OFFERS_MORE = /\b(?:also|too|as well)\b/i
    # The next sentence answers it, so it was asked for effect. The second one
    # holds only for a question that a yes or no would not answer.
    ANSWERED = /\A(?:(?:yes|no|nope)[,.:!]|yes and\b|(?:the )?answer(?: is\b|:)|(?:is|was) the\b)|\bso (?:yes|no)(?:[.,;!]|\z)/i
    ANSWERED_HOW = /\A(?:because\b|by \w+ing\b|i(?:'ve| have)? (?:chose|chosen|decided|picked|opted|went with)\b(?!.*\b(?:for now|until|unless|but)\b))/i
    HOW = /\b(?:how|what|which|where|when|why)\b/i
    ASKED_TO = /\b(?:should|shall|may|can|could) (?:i|we) ([a-z]+)\b/i
    # "Could we have caught this earlier?"
    HINDSIGHT = /\b(?:could|should) (?:i|we) have (?:been|caught|done|made|known|found|kept|built|seen|gone|\w+ed) (?:it|this|that|them|a|an|the)\b/i
    # Somebody else's question, or a sample of one.
    QUOTED = /\b(?:asks|asked|wonders|wondered)\b(?:\s*[:,]|\s+(?:should|shall|may|can|could)\b|[^?:]{0,30}:)|
              \b(?:says|said|wrote|reads|shows)\s*:|\A(?:user\ story|example|faq)\s*:/ix
    OWN = /\bi(?:'ve| have)?(?: \w+)? asked\b|\bas you asked\b/i
    # What the agent would do itself: the only question a heading can be, and
    # one that a list item can be without a lead-in to the user.
    ITEM = /\b(?:should|shall|may|can|could) (?:i|we)\b|\byour?\b/i
    FOR_YOU = /\b(?:you|your|open|decide|decisions?|needs?|needed)\b/i
    QUESTIONS_LEAD = /\bquestions?\b/i
    SAMPLES = /\b(?:faq|form|survey|questionnaire|headings?)\b/i
    SAMPLES_ABOVE = /\A(?:these|those|this|that) (?:is|are|was|were)\b/i

    # Said by the agent later: the matter is closed. Reports of work ("I went
    # ahead", "the branch is merged") do not count, since they are too easily
    # about something close by.
    CLOSED = /\b(?:answered|settled|resolved|moot|withdrawn|withdrew|withdraw)\b|\b(?:you|the user)(?:'ve| have| has)?(?: already)? (?:approved|confirmed)\b|\bthanks for your answer\b/i
    CLOSED_BY_NOT = /\b(?:no longer|don't|do not) need (?:an|your|that|the) (?:answer|reply|input|approval)\b|\bno longer (?:relevant|open|needed)\b|\A(?:never ?mind|disregard)\b/i
    ABOUT_ANSWER = /\b(?:answer|questions?|reply|input|approval|decision)\b/i
    # Only as the reply to a reminder.
    NOT_FOR_USER = /\b(?:that|this|it|those|these|they|neither|none|question|questions|one)\b (?:(?:is|was|are|were)(?:n't| not)?|of .{1,20} (?:is|was|are|were)) (?:really |actually |even )?(?:a question\b|(?:(?:a|an|the) )?(?:question |questions |meant |intended |one )?(?:for|to) (?:you|the user)\b(?! to\b))/i
    RHETORICAL = /\brhetorical\b/i
    DENIES = /n't\b|\b(?:not|neither|none)\b/i
    HEDGES = /\b(?:if|unless|until|when|whether|once|yet|before|after|maybe|might|perhaps|unsure)\b/i
    UNSETTLED = /n't\b|\b(?:not|no|nobody|none|never|nothing|neither|without|cannot|be|get|still|open|pending|waiting|needs?|must|should|want|partly|half|almost|nearly|your question)\b/i
    EVERY = /\b(?:both|all|neither|none|questions|they|those|these)\b/i
    # Words of such a sentence that name no subject. Any other word does.
    CLOSING_WORDS = %w[question questions answered answer settled resolved moot withdrawn withdrew withdraw approved confirmed already longer no not need don
                       doesn isn wasn aren weren relevant needed open user earlier last about has have been was were so both all none neither never mind
                       nevermind disregard reply input approval decision matter thanks since above meant intended one really actually even rhetorical
                       ve as by just only was].freeze
    # The reply to a reminder leaves the question open, or could not ask it.
    LEFT_OPEN = /#{[ '\bstill (?:open|waiting|pending|unanswered|unclear|needs?|undecided|with|up to)\b', '\b(?:is|are|stays?|remains?|left|keep|kept) (?:it |them )?open\b',
                     '\b(?:pending|unanswered|undecided|unavailable|check-?in|defer(?:red|ring)?)\b', '\bno (?:answer|reply|response|decision)\b',
                     '\b(?:waits?|waiting|needs?) (?:for |on )?(?:you|your|the user)\b', '\b(?:until|up to) (?:you|the user)\b',
                     "(?:\\bnot|n't|\\bcannot|\\bunable to|\\bfailed to) (?:\\w+ ){0,2}(?:ask|asked|answered|replied|heard|open|reach|call|use|raise|available)\\b",
                     "(?:\\bwill|'ll|\\bgoing to) (?:\\w+ ){0,2}(?:ask|raise|bring)\\b" ].join('|')}/i
    # Words that carry no subject, for comparing two questions.
    FILLER = %w[a an the i we you it its this that these those to of for on in at and or if is are be do does did may can could should shall
                would will want need still your my me now then please answer question open waiting before which what when where how who].freeze
    SAME = 0.6

    COMMITS = "(?:i'll|i will|i'm going to|i am going to|i'm gonna|let me|(?:\\A|, |\\band |\\bthen )will)"
    PROMISES = [
      /#{COMMITS} (?:\w+ ){0,3}?(?:report back(?! to (?!you\b))|get back to you|let you know|update you|tell you|ping you|follow up|keep you posted)\b/i,
      /#{COMMITS} (?:\w+ ){0,3}?(?:paste|send|share|post)\b.{0,40}\b(?:output|results?|logs?|it|here|you)\b/i,
      /\A(?:ok(?:ay)?,? )?(?:i'm )?(?:running|trying|doing|testing|checking) (?:it|that|this)(?: right)? now\b/i
    ].freeze
    HEDGED = /\b(?:if|unless|in case|might|maybe|anything else)\b/i
    ACKNOWLEDGES = /\b(?:#{[ 'wait', 'waiting', 'stand(?:ing)? by', 'be here', 'take your time', 'sounds good',
                             '(?:when|once|after|whenever) you', 'let me know', 'send', 'paste', 'share', 'tell me',
                             'pick (?:this|it|up)', 'hold', 'holding', 'ready when' ].join('|')})\b/i

    module_function

    # The sentence that asks, or nil when the message is not clearly a wait.
    # `promise` is what the user said they would do, from .promise.
    def wait(message, promise: nil)
      lines, held = sentences(message)
      lines = lines.last(WINDOW)
      found = asked(lines)
      found ||= promise if promise && lines.any? { |line| line.match?(ACKNOWLEDGES) && !line.match?(HEDGED) }
      found && restore(found, held)
    end

    # The sentence in which the user takes the next step ("I'll report back").
    def promise(text)
      lines, held = sentences(text)
      found = (lines.first(WINDOW) | lines.last(WINDOW)).find { |line| !line.match?(HEDGED) && PROMISES.any? { |regex| line.match?(regex) } }
      found && restore(found, held)
    end

    # Every direct question to the user in the message, oldest first. Left out:
    # samples and somebody else's questions, and one that the next statement
    # clearly answers.
    def questions(message)
      blocks, held = blocks(message)
      lead = ''
      after = statements_below(blocks)
      blocks.each_with_index.flat_map do |(kind, lines), index|
        below = after[index]
        following = kind == :heading ? below : ''
        found = lines.each_index.reverse_each.select do |at|
          line = lines[at]
          unless line.end_with?('?')
            following = line
            next false
          end

          to_user?(line, kind, lead, below) && !answered?(line, following, kind)
        end.reverse
        lead = lines.last unless kind == :item
        found.map { |at| restore(lines[at], held) }
      end
    end

    # Whether a reply to a reminder says that the question is still open, is
    # asked later or could not be asked.
    def left_open?(message) = sentences(message).first.any? { |line| line.match?(LEFT_OPEN) && !dismisses?(line) }

    # Whether a wait is only for the answer to a question, which has its own reminders.
    def for_an_answer?(line) = line.match?(LEFT_OPEN) && line.match?(ABOUT_ANSWER)

    # Whether a question says nothing that the other does not.
    def within?(one, other)
      words = subject(one)
      words.empty? ? one.casecmp?(other) : (words - subject(other)).empty?
    end

    # Whether two questions are one, worded again: the shorter one's words are
    # mostly in the other. A single word is enough only between short ones.
    def same?(one, other)
      few, many = [ subject(one), subject(other) ].sort_by(&:size)
      return one.casecmp?(other) if few.empty?
      return false if few.size == 1 && many.size > 2

      (few & many).size >= few.size * SAME
    end

    # Which of the open questions the message plainly closes. A sentence that
    # names a subject closes the one question that has all of it. One that names
    # none closes the only open one, if it speaks of a question or an answer or is
    # the reply to a reminder. In doubt all stay open.
    def settled(message, questions, reminded: false)
      lines, held = sentences(message)
      lines.reject { |line| line.end_with?('?') || line.match?(HEDGES) }.flat_map do |line|
        restore(line, held).split(/[,;:]\s+|\s+(?:and|but)\s+/).flat_map do |part|
          next [] unless closes?(part) || (reminded && dismisses?(part))

          named = subject(part) - CLOSING_WORDS
          next [] if named.empty? && !reminded && !part.match?(ABOUT_ANSWER)

          found = questions.select { |question| (named - subject(question)).empty? }
          found.one? || part.match?(EVERY) ? found : []
        end
      end.uniq
    end

    # A wide net for the judge, which then decides. Never used to escalate.
    def candidate?(message, promise: nil)
      return false if message.to_s.strip.empty?

      !promise.nil? || message.match?(/\?|\b(?:you|your|let me know|tell me|waiting|standing by|paste|please)\b/i)
    end

    # The last sentence, as the name of a message the rule is unsure of.
    def closing(message)
      lines, held = sentences(message)
      restore(lines.last.to_s, held)
    end

    def asked(lines)
      lines = lines.map { |line| line.gsub(/\b(tell me|let me know|see|check|confirm) if (?=(?:it|this|that|the)\b)/i, '\1 whether ') }
      lines.each_with_index.reverse_each do |line, index|
        next if line.match?(VETO) || direct?(line)
        return line if stated?(line) || report_now?(line) || act_and_report?(line, lines[index + 1])
      end
      last = lines.last.to_s
      last if last.end_with?('?') && !direct?(last) && !last.match?(VETO) && !last.match?(ASIDE) && QUESTIONS.any? { |regex| last.match?(regex) }
    end

    # For each block the first sentence below it that is not in a list.
    def statements_below(blocks)
      below = ''
      blocks.reverse.map do |kind, lines|
        found = below
        below = lines.first unless kind == :item
        found
      end.reverse
    end

    def closes?(part) = part.match?(CLOSED_BY_NOT) || (part.match?(CLOSED) && !part.match?(UNSETTLED))

    def dismisses?(part) = part.match?(DENIES) && part.match?(NOT_FOR_USER) || (part.match?(RHETORICAL) && !part.match?(DENIES))

    def to_user?(line, kind, lead, below)
      return false if !direct?(line) || line.match?(HINDSIGHT)
      return false if quoted?(line) || (lead.end_with?(':') && quoted?(lead))
      return true if kind == :plain
      return false if sampled?(lead, below)

      line.match?(ITEM) || line.match?(OWED) || (kind == :item && (lead.match?(FOR_YOU) || lead.match?(QUESTIONS_LEAD)))
    end

    def sampled?(lead, below)
      (lead.match?(SAMPLES) && !lead.match?(FOR_YOU)) || (below.match?(SAMPLES_ABOVE) && below.match?(SAMPLES))
    end

    def quoted?(line) = line.match?(QUOTED) && !line.match?(OWN)

    def answered?(line, following, kind)
      return false if line.match?(OWED)
      return true if following.match?(ANSWERED) || (line.match?(HOW) && following.match?(ANSWERED_HOW))
      return true if !firm?(line) && following.match?(TOLD)

      verb = line[ASKED_TO, 1]&.downcase or return false
      # "Can we reuse it? The keys match, so I reused it.", "### Can I cancel?" over "Cancel any time."
      following.match?(/\bso i #{verb.delete_suffix('e')}ed (?:it|them|that|this)\b/i) || (kind == :heading && following.match?(/\A#{verb}\b/i))
    end

    def direct?(line)
      return false unless line.end_with?('?')
      return true if line.match?(OWED)
      return false if line.match?(EXTRA)

      firm?(line) || line.match?(LOOSE)
    end

    def firm?(line)
      line.match?(OWED) || DIRECT.any? { |regex| line.match?(regex) } || (line.match?(MAY_WANT) && line.match?(CHOICE) && !line.match?(OFFERS_MORE))
    end

    def subject(text)
      text.downcase.tr("\u2019", "'").scan(/[a-z0-9][a-z0-9_.-]*[a-z0-9]/) - FILLER
    end

    def stated?(line)
      return false if line.match?(DESCRIBES)

      STATED.any? { |regex| line.match?(regex) } || (line.match?(NEEDS) && !line.match?(NEEDS_NOT))
    end

    def report_now?(line)
      return false if line.match?(CODE_TALK) && !line.match?(/\b(?:me|here)\b/i)

      !line.end_with?('?') && !line.match?(SOFT) && !line.match?(ELSEWHERE) && REPORT_NOW.any? { |regex| line.match?(regex) }
    end

    # "Run it and tell me what it prints", in one sentence or two. A look at
    # finished work ("try it and let me know how it goes") is a closer.
    def act_and_report?(line, following)
      return false unless line.match?(ACTION)

      report = [ line, following.to_s ].find { |text| text.match?(REPORT) }
      return false if report.nil? || report.match?(VETO) || report.match?(SOFT) || report.match?(ELSEWHERE)

      !(line.match?(LOOK) && report.match?(/\bhow it goes\b/i))
    end

    # Plain sentences without code, quotes, tables or markup. Inline code and
    # quoted words become placeholders, so their content is never read as the
    # speaker's own words; `restore` puts them back for display.
    def sentences(text)
      blocks, held = blocks(text)
      [ blocks.flat_map(&:last), held ]
    end

    # The same by paragraph: [ [ :plain, :heading or :item, sentences ] ].
    def blocks(text)
      held = []
      keep = lambda do |part|
        held << part
        "HELD#{held.size - 1}X"
      end
      text = text.to_s.dup.force_encoding('UTF-8').scrub(' ').tr("\u2018\u2019\u201c\u201d\u0001\u0002", %q(''""  ))
      text = text.gsub(/^[ \t]*(```|~~~).*?(?:^[ \t]*\1[^\n]*$|\z)/m, "\n").gsub(/^\s*[>|].*$/, "\n")
      text = text.gsub(/`[^`\n]+`/, &keep).gsub(/"[^"\n]{1,300}"/, &keep)
      text = text.gsub(/!?\[([^\]\n]*)\]\([^)\n]*\)/, '\1').gsub(/^\s*(?:[-+*]|\d+[.)])\s+/, "\n\n\u0002")
      text = text.gsub(/^[ \t]*#+[ \t]+(.*)$/, "\n\n\u0001\\1\n\n").gsub(/\*+|__/, '')
      found = text.split(/\n[ \t]*\n/).map do |block|
        kind = { "\u0001" => :heading, "\u0002" => :item }.fetch(block.lstrip[0], :plain)
        [ kind, block.delete("\u0001\u0002").gsub(/\s+/, ' ').strip.split(/(?<=[.!?])\s+/) ]
      end
      [ found.reject { |_, lines| lines.empty? }, held ]
    end

    def restore(line, held) = line.gsub(/HELD(\d+)X/) { held[Regexp.last_match(1).to_i] }

    private_class_method :asked, :statements_below, :closes?, :dismisses?, :to_user?, :sampled?, :quoted?, :answered?, :direct?, :firm?, :subject, :stated?, :report_now?, :act_and_report?,
                         :sentences, :blocks, :restore
  end

  # When the user said they would be back. Returns a Time, nil when no time was
  # given, or :unparsed when one was given that has more than one reading ("at
  # 5", "after lunch", "in 1-2 hours"). A clock time is local time.
  module ReturnTime
    MAX_S = 7 * 86_400
    CONTEXT = /\b(?:back|return|report|let you know|update you|ping you|tell you|check in|get to (?:it|this|that)|give me|need|gone|away|out|afk|offline)\b/i
    NUMBERS = { 'a' => 1, 'an' => 1, 'one' => 1, 'two' => 2, 'three' => 3, 'four' => 4, 'five' => 5, 'ten' => 10, 'fifteen' => 15,
                'twenty' => 20, 'thirty' => 30, 'forty' => 40, 'half an' => 0.5 }.freeze
    UNITS = { 'm' => 60, 'h' => 3600, 'd' => 86_400 }.freeze
    ABOUT = '(?:(?:about|around|roughly|another|like|~)\s*)*'
    SPAN = /\b(?:in|for|give me|need|another)\s+#{ABOUT}(half an|\d+(?:\.\d+)?|[a-z]+)\s*(minutes?|mins?|m|hours?|hrs?|h|days?)\b/i
    CLOCK = /\b(?:at|by|after|around|about|until|till)\s+(?:(\d{1,2})(?::(\d{2}))?\s*([ap])?\.?(?:(?<=[ap])m\b|(?<=[ap]\.)m\b)?|(noon)\b)/i
    MORE = /\A\.?\s*(?:or|and|to|-|\/)\s*(?:an?|half|\d|two|three|so)/i
    ZONE = /\A\.?\s*\(?(?:utc|gmt|[ecmp][sd]?t|cet|cest|bst|ist|jst|aest|eastern|pacific|central|mountain)\b/i
    OTHER_DAY = /\b(?:mon|tues|wednes|thurs|fri|satur|sun)day\b|\bnext (?:week|month)\b|\b\d{1,2}\/\d{1,2}\b|\b\d{4}-\d\d-\d\d\b/i
    VAGUE = /\b(?:tomorrow|tonight|later|soon|after (?:lunch|dinner|work|the|my)|this (?:afternoon|evening)|in (?:a|an|\d|the|two|three) ?\S*)/i

    module_function

    def parse(text, now)
      found = text.to_s.tr("\u2019", "'").split(/(?<=[.!?])\s+|\n+/).select { |line| line.match?(CONTEXT) }
                  .map { |line| read(line, now) }.compact.uniq
      return if found.empty?

      found.one? ? found.first : :unparsed
    end

    def read(line, now)
      spans = matches(line, SPAN).filter_map { |m| span(m, now) }
      clocks = matches(line.gsub(SPAN, ' '), CLOCK).map { |m| clock(m, now, line.match?(/\btomorrow\b/i)) }
      times = spans + clocks
      return (:unparsed if line.match?(VAGUE) || line.match?(OTHER_DAY)) if times.empty?
      return :unparsed if times.size > 1 || line.match?(OTHER_DAY) || (clocks.empty? && line.match?(/\btomorrow\b/i))

      at = times.first
      at.is_a?(Time) && at > now && at - now <= MAX_S ? at : :unparsed
    end

    def matches(line, regex) = line.to_enum(:scan, regex).map { Regexp.last_match }

    def span(match, now)
      word = match[1].downcase
      amount = word.match?(/\A\d/) ? word.to_f : NUMBERS[word]
      return if amount.nil?
      return :unparsed if match.post_match.match?(MORE)

      now + amount * UNITS.fetch(match[2][0].downcase)
    end

    def clock(match, now, tomorrow)
      return :unparsed if match.post_match.match?(MORE) || match.post_match.match?(ZONE)

      hour, minute, half = match[4] ? [ 12, 0, nil ] : [ match[1].to_i, match[2].to_i, match[3]&.downcase ]
      if half
        return :unparsed unless hour.between?(1, 12)

        hour = (hour % 12) + (half == 'p' ? 12 : 0)
      elsif match[4].nil? && !(hour.between?(13, 23) && match[2])
        return :unparsed
      end
      return :unparsed if minute > 59

      day = Date.new(*now.getlocal.to_a.values_at(5, 4, 3)) + (tomorrow ? 1 : 0)
      Time.local(day.year, day.month, day.day, hour, minute)
    end

    private_class_method :read, :matches, :span, :clock
  end
end
