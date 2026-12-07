# Summary workbook and plots of the many-seed runs of BalancingChurn (src/lib/experiments/balancing_churn.jl).
#
# Reads results/balancing_churn/seeds/cluster{c}_{storage}/summary.csv (and mtus.csv for the breakdown by agent) and writes into
# results/balancing_churn/seeds/summary/:
#   balancing_churn.xlsx          one row per cluster, storage size and design: swap volume, its required and excess
#                                 parts and the same-price indicator across seeds; the net trades of each responder as
#                                 solved and with the least trading, in all, wind-decrease and wind-increase MTUs
#   swap_volume.png               swap volume vs required swap volume, across seeds
#   swap_volume_bars.png          the same as side-by-side bars of the means
#   swap_by_agent.png             swap volume each responder takes over and gives up (sheets "swap by agent", "swap pairs")
#   same_price_indicator.png      share of swap volume and of MTUs meeting the same-price (next MTU) condition
#
#   julia --project=. -e 'include("src/lib/post_analysis/analyses/post_analysis_balancing_churn.jl"); PostAnalysisBalancingChurn.PerformAnalysis()'

module PostAnalysisBalancingChurn

using CSV, DataFrames, XLSX, Plots, StatsPlots, Statistics

include("./post_analysis_error_realization_sweep.jl")
const E = PostAnalysisErrorRealizationSweep

const STORAGES = ["small", "large"]
const DESIGNS = ["fixed" => "Fixed 36", "rolling" => "Rolling 36"]
const RESPONDERS = ["peak" => "Peak", "storage" => "Storage", "demand_high" => "Demand, high bid",
    "demand_moderate" => "Demand, moderate bid", "spillage" => "Wind spillage"]
const SEGMENTS = ["" => "all MTUs", "_decrease" => "wind-decrease MTUs", "_increase" => "wind-increase MTUs"]

function Load(root)
    frames = DataFrame[]
    for dir in readdir(root; join=true)
        path = joinpath(dir, "summary.csv")
        isfile(path) && push!(frames, CSV.read(IOBuffer(read(path)), DataFrame))
    end
    isempty(frames) && error("no summary.csv under $root")
    df = vcat(frames...)
    df.mtu_share_next = 100 .* df.same_next_mtus ./ df.mtus
    df.swap_to_wind = df.swap ./ df.abs_wind_change
    return df
end

Cases(df) = [(c, s, d) for c in sort(unique(df.cluster)) for s in STORAGES for (d, _) in DESIGNS
             if any((df.cluster .== c) .& (df.storage .== s) .& (df.design .== d))]
Rows(df, c, s, d) = df[(df.cluster.==c).&(df.storage.==s).&(df.design.==d), :]
Key(c, s, d, n) = (Cluster=c, Storage=s, Design=d, Seeds=n)

function SwapTable(df)
    return DataFrame(map(Cases(df)) do (c, s, d)
        x = Rows(df, c, s, d)
        m(col) = mean(skipmissing(x[!, col]))
        merge(Key(c, s, d, nrow(x)), (;
            Symbol("Wind forecast change, total size (MWh)") => m(:abs_wind_change),
            Symbol("Swap volume (MWh)") => m(:swap),
            Symbol("Swap volume P5") => quantile(x.swap, 0.05),
            Symbol("Swap volume P95") => quantile(x.swap, 0.95),
            Symbol("Swap volume / wind change") => m(:swap_to_wind),
            Symbol("Required swap volume (MWh)") => m(:required_swap),
            Symbol("Excess swap volume (MWh)") => m(:excess_swap),
            Symbol("Excess, % of all seeds' swap volume") => 100 * sum(x.excess_swap) / sum(x.swap),
            Symbol("Excess % per seed, P5") => quantile(collect(skipmissing(x.excess_swap_pct)), 0.05),
            Symbol("Excess % per seed, P95") => quantile(collect(skipmissing(x.excess_swap_pct)), 0.95),
            Symbol("Swap volume meeting same price (next MTU) %") => 100 * sum(coalesce.(x.same_next_swap_pct, 0.0) .* x.swap) / 100 / sum(x.swap),
            Symbol("MTUs meeting same price (next MTU) %") => m(:mtu_share_next),
            Symbol("Swap volume meeting same price (any later MTU) %") => 100 * sum(coalesce.(x.same_later_swap_pct, 0.0) .* x.swap) / 100 / sum(x.swap),
            Symbol("MTUs meeting same price (any later MTU) %") => 100 * mean(x.same_later_mtus ./ x.mtus),
            Symbol("Excess meeting same price (next MTU) %") => 100 * sum(x.excess_swap_in_same_next) / sum(x.excess_swap),
            Symbol("Combined SEW (€)") => m(:combined_sew)))
    end)
end

function NetTable(df, suffix)
    return DataFrame([merge(Key(c, s, d, nrow(Rows(df, c, s, d))), (; Symbol("Responder") => label,
        Symbol("Net trade as solved, mean (MWh)") => mean(Rows(df, c, s, d)[!, "trade_$r$suffix"]),
        Symbol("Net trade as solved, std") => std(Rows(df, c, s, d)[!, "trade_$r$suffix"]),
        Symbol("Net trade with least trading, mean (MWh)") => mean(Rows(df, c, s, d)[!, "least_$r$suffix"]),
        Symbol("Net trade with least trading, std") => std(Rows(df, c, s, d)[!, "least_$r$suffix"])))
                      for (c, s, d) in Cases(df) for (r, label) in RESPONDERS])
end

# Who swaps. In one MTU the responders supplying more (positive trades, total U) and those supplying less (total D)
# differ by the wind change, and the swap volume is min(U, D). It is shared within each side in proportion to the trades,
# so the swap volume taken over by the responders sums to it, and so does the swap volume given up; a giver's volume goes
# to the takers in proportion too. A convention only where one side has several responders.
# Returns, per run (cluster, storage, seed, design), wind segment, solution and pair (taker, giver), the volume in MWh.
function SwapPairs(root)
    frames = DataFrame[]
    names_ = first.(RESPONDERS)
    for dir in readdir(root; join=true)
        path = joinpath(dir, "mtus.csv")
        isfile(path) || continue
        x = CSV.read(IOBuffer(read(path)), DataFrame)
        for run in groupby(x, [:cluster, :storage, :seed, :design])
            cluster, storage, seed, design = run.cluster[1], run.storage[1], run.seed[1], run.design[1]
            for (solution, prefix) in (("swap", "trade"), ("required", "least"))
                trades = Matrix{Float64}(run[:, ["$(prefix)_$r" for r in names_]])
                volume = Dict(s => zeros(length(names_), length(names_)) for (s, _) in SEGMENTS)
                for i in axes(trades, 1)
                    q = view(trades, i, :)
                    up, down = max.(q, 0.0), max.(.-q, 0.0)
                    U, D = sum(up), sum(down)
                    min(U, D) > 0 || continue
                    flow = (up ./ U) * (down ./ D)' .* min(U, D)
                    volume[""] .+= flow
                    run.wind_change[i] < 0 && (volume["_decrease"] .+= flow)
                    run.wind_change[i] > 0 && (volume["_increase"] .+= flow)
                end
                push!(frames, DataFrame([(cluster=cluster, storage=String(storage), seed=seed, design=String(design), segment=s,
                    solution=solution, taker=names_[a], giver=names_[b], volume=volume[s][a, b])
                                         for (s, _) in SEGMENTS for a in eachindex(names_) for b in eachindex(names_) if a != b]))
            end
        end
    end
    return vcat(frames...)
end

# mean across seeds of the swap volume each responder takes over (supplies more) and gives up (supplies less)
function AgentTable(flows, df)
    taken = combine(groupby(flows, [:cluster, :storage, :design, :segment, :solution, :taker]), :volume => sum => :volume)
    given = combine(groupby(flows, [:cluster, :storage, :design, :segment, :solution, :giver]), :volume => sum => :volume)
    return DataFrame([begin
        n = nrow(Rows(df, c, s, d))
        total(t, who, solution) = sum(t.volume[(t.cluster.==c).&(t.storage.==s).&(t.design.==d).&(t.segment.==segment).&(t.solution.==solution).&(t[!, who].==r)]) / n
        merge(Key(c, s, d, n), (; Symbol("MTUs") => label, Symbol("Responder") => name,
            Symbol("Swap volume taken over (MWh)") => total(taken, :taker, "swap"),
            Symbol("Swap volume given up (MWh)") => total(given, :giver, "swap"),
            Symbol("Required: taken over (MWh)") => total(taken, :taker, "required"),
            Symbol("Required: given up (MWh)") => total(given, :giver, "required")))
    end for (c, s, d) in Cases(df) for (segment, label) in SEGMENTS for (r, name) in RESPONDERS])
end

# mean across seeds of the swap volume between each pair of responders, largest first within a case
function PairTable(flows, df)
    x = flows[flows.segment.=="", :]
    label = Dict(RESPONDERS)
    rows = NamedTuple[]
    for (c, s, d) in Cases(df)
        case = x[(x.cluster.==c).&(x.storage.==s).&(x.design.==d), :]
        n = nrow(Rows(df, c, s, d))
        t = unstack(combine(groupby(case, [:taker, :giver, :solution]), :volume => (v -> sum(v) / n) => :volume), [:taker, :giver], :solution, :volume)
        sort!(t, :swap; rev=true)
        total = sum(t.swap)
        for r in eachrow(t[t.swap.>=0.5, :])
            push!(rows, merge(Key(c, s, d, n), (; Symbol("Takes over") => label[r.taker], Symbol("From") => label[r.giver],
                Symbol("Swap volume (MWh)") => r.swap, Symbol("Share of the case's swap volume (%)") => 100 * r.swap / total,
                Symbol("Required swap volume (MWh)") => r.required)))
        end
    end
    return DataFrame(rows)
end

# per storage size and cluster: bars above zero = taken over, below zero = given up; black ticks = required
function AgentFigure(table, path)
    short = ["Peak", "Storage", "Demand\nhigh", "Demand\nmod.", "Wind\nspill."]
    all_ = table[table.MTUs.=="all MTUs", :]
    clusters = sort(unique(all_.Cluster))
    storages = [s for s in STORAGES if any(all_.Storage .== s)]
    panels = Any[]
    for s in storages
        limit = 1.15 * max(maximum(all_[all_.Storage.==s, "Swap volume taken over (MWh)"]), maximum(all_[all_.Storage.==s, "Swap volume given up (MWh)"]))
        for (j, c) in enumerate(clusters)
            first_ = isempty(panels)
            p = Plots.plot(; E.panel_style()..., title="Cluster $c - $s storage", ylabel=j == 1 ? "given up ← MWh → taken over" : "",
                titlefontsize=10, xlims=(0.4, 5.6), ylims=(-limit, limit), xticks=(1:5, short), xtickfontsize=7,
                yformatter=y -> y == 0 ? "0" : "$(round(y / 1000; digits=1))k", legend=first_ ? :topright : false, left_margin=9Plots.mm, bottom_margin=6Plots.mm)
            hline!(p, [0.0]; color=E.INK_SECONDARY, linewidth=1, label="")
            for (design, label, color, offset) in (("fixed", "Fixed 36", E.FIXED_COLOR, -0.19), ("rolling", "Rolling 36", E.ROLLING_COLOR, 0.19))
                x = all_[(all_.Cluster.==c).&(all_.Storage.==s).&(all_.Design.==design), :]
                at = collect(1:5) .+ offset
                bar!(p, at, x[!, "Swap volume taken over (MWh)"]; bar_width=0.34, color=color, linecolor=color, label=label)
                bar!(p, at, -x[!, "Swap volume given up (MWh)"]; bar_width=0.34, color=color, linecolor=color, label="")
                for (column, sign_) in (("Required: taken over (MWh)", 1), ("Required: given up (MWh)", -1))
                    scatter!(p, at, sign_ .* x[!, column]; marker=:hline, markersize=7, markerstrokewidth=2, markercolor=E.INK, markerstrokecolor=E.INK,
                        label=first_ && design == "rolling" && sign_ == 1 ? "Required swap volume" : "")
                end
            end
            push!(panels, p)
        end
    end
    figure = Plots.plot(panels...; layout=(length(storages), length(clusters)), size=(520 * length(clusters), 400 * length(storages) + 50), dpi=150,
        background_color=E.SURFACE, plot_title="Swap volume by participant (mean of seeds)", plot_titlefontsize=12, plot_titlefontcolor=E.INK)
    savefig(figure, path)
end

function Interpretation()
    rows = [
        "Balancing trade" => "A responder's dispatch in an MTU's own clearing minus the plan of the clearing one MTU earlier; positive = energy injected (demand: consumed less; spillage: spilled less).",
        "Swap volume" => "Energy one responder sells while another buys it back: (sum of |trades| - |wind forecast change|) / 2, summed over the 144 analysed MTUs.",
        "Required swap volume" => "The swap volume left when the clearing is re-solved to trade as little as possible in the balancing MTU while keeping welfare within 0.01 EUR of the optimum. Judged clearing by clearing on the history of the solved run; not a run with a different tie-break.",
        "Excess swap volume" => "Swap volume minus required swap volume: it can be removed from a balancing clearing without reducing its welfare. Excess means unnecessary for welfare, not wrong: the solver's schedule is just as optimal.",
        "Swap by agent" => "Taken over = a responder supplies more while another supplies less (demand: consumes less; spillage: spills less); given up = the reverse. Per MTU each side sums to the swap volume; where a side has several responders it is shared in proportion to their trades.",
        "Required by agent" => "The split of the required swap volume among responders need not be unique. Do not read swap minus required per agent as that agent's excess.",
        "Same price" =>"Balancing price = the previous clearing's price of the MTU = the balancing clearing's price of the next MTU (or of any later MTU of its window).",
        "Least-trading net trades" => "The minimum total is well defined; how responders share it need not be, so they are not true agent shares.",
        "Means" => "Means across seeds; percentages named '% of all seeds' or 'meeting' are of the volumes summed over seeds.",
    ]
    return DataFrame(Item=first.(rows), Interpretation=last.(rows))
end

function Panel(df, storage, series, title, ylabel; legend)
    clusters = sort(unique(df.cluster[df.storage.==storage]))
    p = Plots.plot(; E.panel_style()..., title=title, ylabel=ylabel, titlefontsize=10, xlims=(0.4, length(clusters) + 0.6),
        xticks=(1:length(clusters), ["Cluster $c" for c in clusters]), legend=legend ? :topleft : false, left_margin=8Plots.mm)
    offsets = range(-0.3, 0.3; length=length(series))
    for (i, c) in enumerate(clusters), ((design, column, color, alpha, label), offset) in zip(series, offsets)
        x = Float64.(coalesce.(Rows(df, c, storage, design)[!, column], 0.0))
        boxplot!(p, fill(i + offset, length(x)), x; color=color, fillcolor=color, fillalpha=alpha, linecolor=color, linewidth=1.5,
            markershape=:circle, markersize=2, markercolor=E.SURFACE, markerstrokecolor=color, whisker_width=:half, bar_width=0.16, label=i == 1 ? label : "")
    end
    return p
end

function Figure(df, rows, path, heading)
    storages = [s for s in STORAGES if any(df.storage .== s)]
    panels = [Panel(df, s, series, "$title - $s storage", ylabel; legend=i == 1 && j == 1) for (i, (series, title, ylabel)) in enumerate(rows) for (j, s) in enumerate(storages)]
    figure = Plots.plot(panels...; layout=(length(rows), length(storages)), size=(700 * length(storages), 380 * length(rows) + 50),
        background_color=E.SURFACE, plot_title=heading, plot_titlefontsize=12, plot_titlefontcolor=E.INK)
    savefig(figure, path)
end

# mean swap volume and required swap volume side by side per cluster; both storage sizes on one scale
function BarFigure(df, path)
    storages = [s for s in STORAGES if any(df.storage .== s)]
    series = [("fixed", "swap", E.FIXED_COLOR, 1.0, "Fixed 36, swap volume"), ("fixed", "required_swap", E.FIXED_COLOR, 0.25, "Fixed 36, required swap volume"),
        ("rolling", "swap", E.ROLLING_COLOR, 1.0, "Rolling 36, swap volume"), ("rolling", "required_swap", E.ROLLING_COLOR, 0.25, "Rolling 36, required swap volume")]
    offsets = [-0.31, -0.13, 0.13, 0.31]
    top = 1.15 * maximum(mean(Rows(df, c, s, d).swap) for (c, s, d) in Cases(df))
    panels = map(enumerate(storages)) do (j, s)
        clusters = sort(unique(df.cluster[df.storage.==s]))
        p = Plots.plot(; E.panel_style()..., title="$(uppercasefirst(s)) storage", ylabel=j == 1 ? "swap volume (MWh, mean of seeds)" : "",
            titlefontsize=11, xlims=(0.5, length(clusters) + 0.5), ylims=(0, top), xticks=(1:length(clusters), ["Cluster $c" for c in clusters]),
            yformatter=y -> y == 0 ? "0" : "$(round(Int, y / 1000))k", legend=j == 1 ? :topleft : false, left_margin=10Plots.mm, bottom_margin=5Plots.mm)
        for ((design, column, color, alpha, label), offset) in zip(series, offsets)
            heights = [mean(Rows(df, c, s, design)[!, column]) for c in clusters]
            x = collect(1:length(clusters)) .+ offset
            bar!(p, x, heights; bar_width=0.16, color=color, fillalpha=alpha, linecolor=color, linewidth=1, label=label)
            annotate!(p, [(xi, h + 0.012 * top, Plots.text(Thousands(h), 7, E.INK_SECONDARY, :left, :vcenter; rotation=90)) for (xi, h) in zip(x, heights)])
        end
        p
    end
    figure = Plots.plot(panels...; layout=(1, length(storages)), size=(700 * length(storages), 520), dpi=160, background_color=E.SURFACE,
        plot_title="Balancing swap volume: total vs required at equal welfare (the gap is excess)", plot_titlefontsize=12, plot_titlefontcolor=E.INK)
    savefig(figure, path)
end

# whole MWh with a thousands separator
Thousands(v) = replace(string(round(Int, v)), r"(?<=\d)(?=(\d{3})+$)" => ",")

function PerformAnalysis(; root="results/balancing_churn/seeds", output_dir=joinpath(root, "summary"))
    df = Load(root)
    mkpath(output_dir)
    sheets = Pair{String,DataFrame}["swap volume" => SwapTable(df)]
    append!(sheets, ["net trades, $(replace(label, " MTUs" => ""))" => NetTable(df, suffix) for (suffix, label) in SEGMENTS])
    flows = SwapPairs(root)
    agents = AgentTable(flows, df)
    push!(sheets, "swap by agent" => agents, "swap pairs" => PairTable(flows, df))
    AgentFigure(agents, joinpath(output_dir, "swap_by_agent.png"))
    # the two sides of every case must add up to its swap volume
    for (c, s, d) in Cases(df), (column, source) in (("Swap volume", :swap), ("Required", :required_swap))
        a = agents[(agents.Cluster.==c).&(agents.Storage.==s).&(agents.Design.==d).&(agents.MTUs.=="all MTUs"), :]
        prefix = source == :swap ? "Swap volume " : "Required: "
        for side in ("taken over", "given up")
            got, want = sum(a[!, "$prefix$side (MWh)"]), mean(Rows(df, c, s, d)[!, source])
            isapprox(got, want; atol=max(1.0, 1e-4 * want)) || error("$column $side for cluster $c $s $d: $got vs $want")
        end
    end
    push!(sheets, "interpretation" => Interpretation())
    XLSX.writetable(joinpath(output_dir, "balancing_churn.xlsx"), sheets...; overwrite=true)

    volumes = [("fixed", "swap", E.FIXED_COLOR, 0.5, "Fixed, swap volume"), ("fixed", "required_swap", E.FIXED_COLOR, 0.05, "Fixed, required"),
        ("rolling", "swap", E.ROLLING_COLOR, 0.5, "Rolling, swap volume"), ("rolling", "required_swap", E.ROLLING_COLOR, 0.05, "Rolling, required")]
    Figure(df, [(volumes, "Swap volume", "MWh")], joinpath(output_dir, "swap_volume.png"),
        "Balancing swap volume across error realizations: total vs required at equal welfare")
    BarFigure(df, joinpath(output_dir, "swap_volume_bars.png"))
    indicator(column) = [("fixed", column, E.FIXED_COLOR, 0.3, "Fixed 36"), ("rolling", column, E.ROLLING_COLOR, 0.3, "Rolling 36")]
    Figure(df, [(indicator("same_next_swap_pct"), "Swap volume meeting the same-price condition", "%"),
            (indicator("mtu_share_next"), "MTUs meeting the same-price condition", "%")],
        joinpath(output_dir, "same_price_indicator.png"), "Same price as the last energy clearing and the next MTU, across error realizations")
    println("balancing churn summary written to $output_dir ($(nrow(df)) rows)")
    return sheets
end

end;
