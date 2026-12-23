import Foundation

extension Bot {
    /// Jobs most teams repeat every day. Each only reads and reports until its owner decides otherwise,
    /// and its precheck keeps Claude Code closed when there is nothing to look at.
    public static var templates: [Bot] {
        func make(_ id: String, _ name: String, _ symbol: String, _ color: String, _ instructions: String, _ change: (inout Bot) -> Void) -> Bot {
            var bot = Bot(name: L10n.text(name), instructions: L10n.text(instructions))
            bot.id = "template:" + id; bot.symbol = symbol; bot.color = color; bot.weekdays = ScheduledAgent.weekdaysOnly
            change(&bot); return bot
        }
        return [
            make("reviews", "Reviews de PR", "checklist", "blue",
                 "Busca los pull requests abiertos donde piden mi review. Lee cada diff y su conversación y revisa que sea correcto, que tenga pruebas y qué riesgos trae. Dame una lista corta con tu veredicto y un borrador de comentarios por PR. No publiques nada hasta que yo lo apruebe.") {
                $0.every = 30; $0.time = 8 * 60; $0.until = 18 * 60
                $0.precheck = "gh search prs --review-requested=@me --state=open --json url --jq '.[].url' | grep -q ."
            },
            make("merge", "PR por mergear", "arrow.triangle.merge", "purple",
                 "Repasa mis pull requests abiertos. Di cuáles están listos para mergear y qué frena a los demás: CI, conflictos, reviews pendientes o comentarios sin responder. Prepara un borrador de cada respuesta. No comentes ni hagas merge hasta que yo lo apruebe.") {
                $0.time = 9 * 60
                $0.precheck = "gh search prs --author=@me --state=open --json url --jq '.[].url' | grep -q ."
            },
            make("cluster", "Logs del cluster", "server.rack", "teal",
                 "Revisa el cluster de Kubernetes del contexto actual sin cambiar nada: pods que fallan o se reinician, errores repetidos en los logs de las últimas 24 horas, eventos de aviso, volúmenes casi llenos y certificados por vencer. Ordena lo que encuentres por gravedad, con la causa probable y el arreglo que propones. Compara con tu revisión anterior.") {
                $0.time = 7 * 60 + 30; $0.weekdays = ScheduledAgent.everyDay; $0.precheck = "kubectl get --raw /readyz"
            },
            make("coverage", "Alertas que faltan", "eye.trianglebadge.exclamationmark", "orange",
                 "Busca lo que puede fallar sin que nadie se entere. Compara los servicios y tareas que corren con las alertas y monitores que existen, y con los incidentes recientes. Lista cada hueco con el riesgo que trae y la alerta que propones, lista para copiar. No cambies nada hasta que yo lo apruebe.") {
                $0.time = 10 * 60; $0.weekdays = [2]
            },
            make("alerts", "Afinar alertas", "bell.badge", "pink",
                 "Revisa las alertas que se dispararon en la última semana. Separa las que pidieron una acción de las que solo hicieron ruido, y propón para cada ruidosa un umbral, una duración o su retirada, con los datos que lo respaldan. No cambies nada hasta que yo lo apruebe.") {
                $0.time = 11 * 60; $0.weekdays = [6]
            },
            make("aws", "Costos de AWS", "dollarsign.circle", "gray",
                 "Mira el gasto de AWS con Cost Explorer, solo lectura. Compara ayer y el mes con los periodos anteriores, señala los servicios que más subieron y por qué, y busca ahorros: recursos sin uso, tamaños de más, almacenamiento viejo y compromisos que convengan. Estima el ahorro mensual de cada idea. Cost Explorer cobra por consulta, así que haz pocas. No cambies nada.") {
                $0.time = 8 * 60 + 30; $0.weekdays = ScheduledAgent.everyDay; $0.precheck = "aws sts get-caller-identity"
            },
        ]
    }
    /// A new bot from a template, with its own id and conversation.
    public func instantiated(profile: String) -> Bot {
        var bot = self
        bot.id = UUID().uuidString; bot.profile = profile; bot.created = Date()
        bot.conversation = UUID().uuidString.lowercased(); bot.started = false; bot.lastRun = nil; bot.lastResult = nil
        return bot
    }
    /// One line for lists: when it runs and how the last run went.
    public var summary: String {
        func clock(_ minutes: Int) -> String { String(format: "%02d:%02d", minutes / 60, minutes % 60) }
        var parts: [String] = []
        if isScheduled {
            let days = weekdays == ScheduledAgent.everyDay ? L10n.text("Todos los días")
                : weekdays == ScheduledAgent.weekdaysOnly ? L10n.text("Lunes a viernes")
                : weekdays.sorted().map { Calendar.current.shortWeekdaySymbols[$0 - 1] }.joined(separator: " ")
            if let every {
                parts.append(L10n.format("Cada %d min", every))
                if time != nil || until != nil { parts.append(clock(time ?? 0) + "–" + clock(until ?? 24 * 60 - 1)) }
            } else if let time { parts.append(clock(time)) }
            parts.append(days)
            if !enabled { parts.append(L10n.text("Pausado")) }
        } else { parts.append(L10n.text("Cuando lo abras")) }
        if let lastRun, let lastResult {
            let when = lastRun.formatted(date: .abbreviated, time: .shortened)
            switch lastResult {
            case .started: parts.append(L10n.format("Corrió %@", when))
            case .nothingToDo: parts.append(L10n.format("Nada que hacer %@", when))
            case .stillRunning: parts.append(L10n.format("Saltado %@: el anterior seguía trabajando", when))
            case .failed: parts.append(L10n.format("No pudo abrirse %@", when))
            }
        }
        return parts.joined(separator: " · ")
    }
}
