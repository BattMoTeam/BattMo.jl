# # Material and element mass shares of commercial NMC811 and LFP cells
#
# This example uses the BattMo cell-mass routines (`compute_electrode_coating_mass`,
# `compute_current_collector_mass`, `compute_separator_mass`, `compute_electrolyte_mass`)
# on two of the default BattMo parameter sets for commercial cells:
#
# - `chen_2020`: LG INR 21700 M50, NMC811 / graphite-SiOx (Chen et al. 2020)
# - `xu_2015`  : LP2770120 prismatic, LiFePO4 / graphite (Xu et al. 2015)
#
# and estimates
#
# 1. the share of each component in the mass of the cell internals
#    (coatings + foils + separator + electrolyte, excluding casing/can/pouch), and
# 2. the share of key elements (Ni, Co, Mn, Fe, P, Li, graphite, Cu, Al) in that mass.
#
# The results, assumptions and references are written to an Excel workbook.
#
# Requires: `XLSX` in the active environment (`using Pkg; Pkg.add("XLSX")`).

using BattMo, XLSX, Dates

output_file = get(ENV, "BATTMO_COMPOSITION_XLSX", joinpath(pwd(), "cell_material_composition.xlsx"))

# ## Atomic and molar masses (g/mol), IUPAC standard atomic weights (abridged)

const M = Dict(
    "Li" => 6.94, "Ni" => 58.693, "Co" => 58.933, "Mn" => 54.938,
    "Fe" => 55.845, "P" => 30.974, "O" => 15.999, "F" => 18.998,
)

# Formula of each cathode active material, as manufactured (fully lithiated).
const CATHODE_FORMULA = Dict(
    "NMC811" => Dict("Li" => 1.0, "Ni" => 0.8, "Mn" => 0.1, "Co" => 0.1, "O" => 2.0),  # LiNi0.8Mn0.1Co0.1O2
    "LFP" => Dict("Li" => 1.0, "Fe" => 1.0, "P" => 1.0, "O" => 4.0),                   # LiFePO4
)
const LIPF6 = Dict("Li" => 1.0, "P" => 1.0, "F" => 6.0)

molar_mass(formula) = sum(n * M[el] for (el, n) in formula)
element_mass_fraction(formula, el) = get(formula, el, 0.0) * M[el] / molar_mass(formula)

# ## Mass breakdown of one repeat unit, based on BattMo
#
# BattMo's default parameter sets describe the cell through the *coated* electrode area
# `ElectrodeGeometricSurfaceArea`, with single-coated foils. In the commercial cells both
# foils are coated on both sides (jelly roll in the 21700, stacked layers in the prismatic
# cell), so each foil serves two coatings. The repeat unit of a commercial cell is therefore
#   ½ Al foil | cathode coating | separator | anode coating | ½ Cu foil
# and we halve the BattMo foil masses (`double_sided_foils = true`). Set it to `false` to
# reproduce BattMo's single-coated bookkeeping (`compute_cell_mass(...; print_breakdown = true)`).

double_sided_foils = true

function cell_breakdown(set_name, cathode; double_sided_foils = true)
    p = load_cell_parameters(; from_default_set = set_name)
    pe, ne = p["PositiveElectrode"], p["NegativeElectrode"]

    m_pe_coat = compute_electrode_coating_mass(p, "PositiveElectrode")
    m_ne_coat = compute_electrode_coating_mass(p, "NegativeElectrode")
    foil_factor = double_sided_foils ? 0.5 : 1.0
    m_al = foil_factor * compute_current_collector_mass(p, "PositiveElectrode")
    m_cu = foil_factor * compute_current_collector_mass(p, "NegativeElectrode")
    m_sep = compute_separator_mass(p)
    m_el = compute_electrolyte_mass(p)

    ## Split the coatings into active material, conductive additive and binder (BattMo mass fractions)
    m_cam = m_pe_coat * pe["ActiveMaterial"]["MassFraction"]
    m_aam = m_ne_coat * ne["ActiveMaterial"]["MassFraction"]
    m_add = m_pe_coat * (pe["ConductiveAdditive"]["MassFraction"] + pe["Binder"]["MassFraction"]) +
        m_ne_coat * (ne["ConductiveAdditive"]["MassFraction"] + ne["Binder"]["MassFraction"])

    ## Tabs: only the pouch parameter set defines tab geometry (one Al and one Cu tab, cut
    ## from the foils, per double-sided layer, i.e. per two repeat units).
    m_tab_al, m_tab_cu = 0.0, 0.0
    cell = p["Cell"]
    if haskey(cell, "TabLength") && haskey(cell, "TabWidth")
        tab_area = cell["TabLength"] * cell["TabWidth"]
        tab_mass(e) = foil_factor * tab_area * e["CurrentCollector"]["Thickness"] * e["CurrentCollector"]["Density"]
        m_tab_al, m_tab_cu = tab_mass(pe), tab_mass(ne)
    end
    m_tabs = m_tab_al + m_tab_cu

    components = [
        "Cathode active material" => m_cam,
        "Anode active material (graphite)" => m_aam,
        "Electrolyte" => m_el,
        "Copper foil (anode current collector)" => m_cu,
        "Aluminium foil (cathode current collector)" => m_al,
        "Separator" => m_sep,
        "Binders, conductive additive and tabs" => m_add + m_tabs,
    ]
    total = sum(last, components)

    ## Elements
    f = CATHODE_FORMULA[cathode]
    n_lipf6 = p["Electrolyte"]["Concentration"] * m_el / p["Electrolyte"]["Density"]  # mol LiPF6
    m_lipf6_el(el) = n_lipf6 * get(LIPF6, el, 0.0) * M[el] / 1000                     # kg
    cam_el(el) = m_cam * element_mass_fraction(f, el)

    elements = [
        "Nickel" => cam_el("Ni"),
        "Cobalt" => cam_el("Co"),
        "Manganese" => cam_el("Mn"),
        "Iron" => cam_el("Fe"),
        "Phosphorus" => cam_el("P") + m_lipf6_el("P"),
        "Lithium" => cam_el("Li") + m_lipf6_el("Li"),
        "Graphite" => m_aam,
        "Copper" => m_cu + m_tab_cu,
        "Aluminium" => m_al + m_tab_al,
    ]

    raw = [
        "Positive electrode coating" => m_pe_coat,
        "Negative electrode coating" => m_ne_coat,
        "Al current collector (BattMo, single-coated)" => compute_current_collector_mass(p, "PositiveElectrode"),
        "Cu current collector (BattMo, single-coated)" => compute_current_collector_mass(p, "NegativeElectrode"),
        "Separator" => m_sep,
        "Electrolyte" => m_el,
    ]
    ## Note: compute_cell_mass(p) currently returns the total *without* current collectors,
    ## so we sum the components ourselves.
    push!(raw, "Total incl. current collectors" => sum(last, raw))

    info = Dict(
        "name" => cell["Name"],
        "title" => p["Metadata"]["Title"],
        "source" => p["Metadata"]["Source"],
        "cathode" => pe["ActiveMaterial"]["Description"],
        "anode" => ne["ActiveMaterial"]["Description"],
        "electrolyte" => get(p["Electrolyte"], "Description", ""),
        "capacity_Ah" => compute_cell_theoretical_capacity(p),
        "area" => cell["ElectrodeGeometricSurfaceArea"],
        "pe_fracs" => (pe["ActiveMaterial"]["MassFraction"], pe["ConductiveAdditive"]["MassFraction"], pe["Binder"]["MassFraction"]),
        "ne_fracs" => (ne["ActiveMaterial"]["MassFraction"], ne["ConductiveAdditive"]["MassFraction"], ne["Binder"]["MassFraction"]),
    )
    return (; components, elements, total, raw, info)
end

cells = [
    "NMC811" => cell_breakdown("chen_2020", "NMC811"; double_sided_foils),
    "LFP" => cell_breakdown("xu_2015", "LFP"; double_sided_foils),
]

# ## Print to the terminal

for (chem, r) in cells
    println("\n== $chem: $(r.info["name"]) ($(r.info["title"])) ==")
    println("Share of cell internals (% of mass)")
    for (k, v) in r.components
        println(rpad("  " * k, 48), round(100 * v / r.total, digits = 1))
    end
    println("Key elements (% of mass of cell internals)")
    for (k, v) in r.elements
        println(rpad("  " * k, 48), round(100 * v / r.total, digits = 2))
    end
end

# ## Write the Excel workbook

pct(x, total) = round(100 * x / total, digits = 2)

XLSX.openxlsx(output_file, mode = "w") do xf
    ## --- Summary ---
    s = xf[1]
    XLSX.rename!(s, "Summary")
    s[1, 1] = "Estimated mass shares of cell internals (excl. casing), based on BattMo default parameter sets"
    s[2, 1] = "Generated $(Dates.today()) with BattMo.jl v$(pkgversion(BattMo)); foils double-side coated: $(double_sided_foils)"
    s[4, 1] = "Share of cell internals (% of mass)"
    s[4, 2] = "NMC811 – $(cells[1][2].info["name"])"
    s[4, 3] = "LFP – $(cells[2][2].info["name"])"
    row = 5
    for (i, (k, _)) in enumerate(cells[1][2].components)
        s[row, 1] = k
        for (j, (_, r)) in enumerate(cells)
            s[row, 1 + j] = pct(r.components[i][2], r.total)
        end
        row += 1
    end
    s[row, 1] = "Total"
    for (j, (_, r)) in enumerate(cells)
        s[row, 1 + j] = pct(r.total, r.total)
    end
    row += 2
    s[row, 1] = "Key elements (% of mass of cell internals)"
    s[row, 2] = "NMC811"
    s[row, 3] = "LFP"
    row += 1
    for (i, (k, _)) in enumerate(cells[1][2].elements)
        s[row, 1] = k
        for (j, (_, r)) in enumerate(cells)
            s[row, 1 + j] = pct(r.elements[i][2], r.total)
        end
        row += 1
    end
    row += 1
    notes = [
        "Notes",
        "1. Cell internals = electrode coatings + Cu/Al foils + separator + electrolyte. Can/pouch, header, mandrel and external tabs are not in BattMo's mass model and are excluded.",
        "2. NMC811 (Chen 2020): the parameter set gives active-material mass fraction 1.0 (binder and conductive additive lumped into the active material), so 'Binders, conductive additive' is 0 and the cathode/anode active material shares include them. The anode is graphite-SiOx and is reported as graphite.",
        "3. LFP (Xu 2015): binder/conductive-additive fractions from the parameter set (cathode 73.5/17.2/9.3 wt% LFP/carbon/binder; anode 95/3/2 wt%). 'Tabs' = foil tab extensions from the BattMo pouch geometry (7 mm x 15 mm per layer).",
        "4. BattMo parameterises each coating as a single-sided layer on its own foil. Commercial cells use double-side coated foils, so foil masses are halved per repeat unit (see sheet 'BattMo component masses' for the uncorrected values).",
        "5. Elements: cathode active material as LiNi0.8Mn0.1Co0.1O2 and LiFePO4 (fully lithiated). Li and P include the LiPF6 salt in the electrolyte. 'Graphite' = anode active material only (carbon black excluded). Remaining mass is O, F, C/H/O of solvents, binders and separator.",
        "6. These are model-based estimates for two specific cells, not measured teardown data.",
    ]
    for n in notes
        s[row, 1] = n
        row += 1
    end

    ## --- Raw BattMo masses ---
    s2 = XLSX.addsheet!(xf, "BattMo component masses")
    s2[1, 1] = "Component masses computed directly by BattMo (single-coated bookkeeping), for the parameterised electrode area"
    s2[3, 1] = "Quantity"
    s2[3, 2] = "NMC811 – chen_2020"
    s2[3, 3] = "LFP – xu_2015"
    s2[4, 1] = "Electrode geometric surface area (m²)"
    s2[5, 1] = "Theoretical capacity (Ah), compute_cell_theoretical_capacity"
    s2[6, 1] = "Cathode coating mass fractions AM/CA/binder"
    s2[7, 1] = "Anode coating mass fractions AM/CA/binder"
    for (j, (_, r)) in enumerate(cells)
        s2[4, 1 + j] = r.info["area"]
        s2[5, 1 + j] = round(r.info["capacity_Ah"], digits = 4)
        s2[6, 1 + j] = join(round.(r.info["pe_fracs"], digits = 3), " / ")
        s2[7, 1 + j] = join(round.(r.info["ne_fracs"], digits = 3), " / ")
    end
    s2[9, 1] = "Mass (g)"
    for (i, (k, _)) in enumerate(cells[1][2].raw)
        s2[9 + i, 1] = k
        for (j, (_, r)) in enumerate(cells)
            s2[9 + i, 1 + j] = round(1000 * r.raw[i][2], digits = 4)
        end
    end
    r0 = 10 + length(cells[1][2].raw) + 1
    s2[r0, 1] = "Mass used in Summary, repeat unit (g)"
    for (i, (k, _)) in enumerate(cells[1][2].components)
        s2[r0 + i, 1] = k
        for (j, (_, r)) in enumerate(cells)
            s2[r0 + i, 1 + j] = round(1000 * r.components[i][2], digits = 4)
        end
    end
    s2[r0 + length(cells[1][2].components) + 1, 1] = "Total"
    for (j, (_, r)) in enumerate(cells)
        s2[r0 + length(cells[1][2].components) + 1, 1 + j] = round(1000 * r.total, digits = 4)
    end

    ## --- Assumptions ---
    s3 = XLSX.addsheet!(xf, "Assumptions")
    s3[1, 1] = "Item"
    s3[1, 2] = "NMC811 – chen_2020"
    s3[1, 3] = "LFP – xu_2015"
    rows = [
        ("Cell", cells[1][2].info["name"], cells[2][2].info["name"]),
        ("Cathode active material (BattMo)", cells[1][2].info["cathode"], cells[2][2].info["cathode"]),
        ("Anode active material (BattMo)", cells[1][2].info["anode"], cells[2][2].info["anode"]),
        ("Electrolyte (BattMo)", cells[1][2].info["electrolyte"], cells[2][2].info["electrolyte"]),
        ("Cathode formula used", "LiNi0.8Mn0.1Co0.1O2", "LiFePO4"),
        ("Cathode molar mass (g/mol)", round(molar_mass(CATHODE_FORMULA["NMC811"]), digits = 3), round(molar_mass(CATHODE_FORMULA["LFP"]), digits = 3)),
        ("LiPF6 molar mass (g/mol)", round(molar_mass(LIPF6), digits = 3), round(molar_mass(LIPF6), digits = 3)),
    ]
    for (i, (a, b, c)) in enumerate(rows)
        s3[1 + i, 1] = a
        s3[1 + i, 2] = b
        s3[1 + i, 3] = c
    end
    r0 = length(rows) + 3
    s3[r0, 1] = "Standard atomic weights (g/mol)"
    for (i, el) in enumerate(["Li", "Ni", "Co", "Mn", "Fe", "P", "O", "F"])
        s3[r0 + i, 1] = el
        s3[r0 + i, 2] = M[el]
    end

    ## --- References ---
    s4 = XLSX.addsheet!(xf, "References")
    refs = [
        ("Used for", "Reference", "DOI / URL"),
        ("Modelling framework and mass calculations (BattMo.jl)", "BattMo.jl – Battery Modelling Toolbox, BattMoTeam / SINTEF. Version $(pkgversion(BattMo)).", "https://doi.org/10.5281/zenodo.17313586 ; https://github.com/BattMoTeam/BattMo.jl"),
        ("NMC811 cell parameters (BattMo set chen_2020, LG INR 21700 M50)", "Chen, C.-H., Brosa Planella, F., O'Regan, K., Gastol, D., Widanage, W. D., Kendrick, E. (2020). Development of Experimental Techniques for Parameterization of Multi-scale Lithium-ion Battery Models. Journal of The Electrochemical Society, 167, 080534.", "https://doi.org/10.1149/1945-7111/ab9050"),
        ("LFP cell parameters (BattMo set xu_2015, LP2770120 prismatic)", "Xu, M., Zhang, Z., Wang, X., Jia, L., Yang, L. (2015). A pseudo three-dimensional electrochemical–thermal model of a prismatic LiFePO4 battery during discharge process. Energy, 80, 303–317.", "https://doi.org/10.1016/j.energy.2014.11.073"),
        ("Atomic weights", "Prohaska, T. et al. (2022). Standard atomic weights of the elements 2021 (IUPAC Technical Report). Pure and Applied Chemistry, 94(5), 573–600.", "https://doi.org/10.1515/pac-2019-0603"),
    ]
    for (i, (a, b, c)) in enumerate(refs)
        s4[i, 1] = a
        s4[i, 2] = b
        s4[i, 3] = c
    end
end

println("\nWrote $output_file")
