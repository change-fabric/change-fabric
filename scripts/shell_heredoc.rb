#!/usr/bin/env ruby
# frozen_string_literal: true

# Splits heredoc bodies out of a Bash command, shared by the prod approval
# guard and the merge guard (#705). A body fed to a command that only stores or
# prints it is data and is dropped; a body a shell or interpreter would run is
# returned to be judged as its own command. An unterminated heredoc keeps its
# text in the command, failing closed instead of hiding the rest of it.
module ShellHeredoc
  module_function

  # [command without bodies, bodies that run, bodies dropped as data]. `runner` matches an opener line
  # that hands its body to something that executes it. With
  # `substitutions_only`, an unquoted body on a non-runner line runs only when
  # it holds `$(` or a backtick (what the shell expands); without it, every
  # unquoted body counts as running.
  def split(command, runner:, substitutions_only: false)
    kept = []
    executed = []
    dropped = []
    open = []
    quote = nil
    command.each_line do |line|
      if (current = open.first)
        next current[:lines] << line unless line.strip == current[:word]

        open.shift
        (runs?(current, substitutions_only) ? executed : dropped) << current[:lines].join
        next
      end
      kept << line
      found, quote = openers(line, quote)
      found.each { |word, quoted| open << { word: word, lines: [], quoted: quoted, runner: line.match?(runner) } }
    end
    open.each { |unterminated| kept.concat(unterminated[:lines]) }
    [ kept.join, executed, dropped ]
  end

  def runs?(heredoc, substitutions_only)
    return true if heredoc[:runner]
    return false if heredoc[:quoted]

    !substitutions_only || heredoc[:lines].join.match?(/\$\(|`/)
  end

  # [[delimiter, quoted?], quote state] for each heredoc operator on the line that sits outside
  # shell quotes (inside double quotes only within a $(...)). Leaves the quote
  # state at the end of the line so a quote can span lines.
  def openers(line, quote)
    found = []
    depth = 0
    i = 0
    while i < line.size
      char = line[i]
      if quote == "'"
        quote = nil if char == "'"
      elsif char == '\\'
        i += 1
      elsif quote == '"' && depth.zero?
        if char == '$' && line[i + 1] == '('
          depth += 1
          i += 1
        else
          quote = nil if char == '"'
        end
      elsif char == '$' && line[i + 1] == '('
        depth += 1
        i += 1
      elsif char == ')' && depth.positive?
        depth -= 1
      elsif char.match?(/['"]/)
        quote = char
      elsif (match = line[i..].match(/\A<<(?!<)-?\s*(['"]?)([A-Za-z_]\w*)\1/))
        found << [ match[2], !match[1].empty? ]
        i += match[0].size - 1
      end
      i += 1
    end
    [ found, quote ]
  end
end
