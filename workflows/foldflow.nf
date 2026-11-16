/*
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
    IMPORT MODULES / SUBWORKFLOWS / FUNCTIONS
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
*/

include { RFDIFFUSION  } from '../modules/local/rfdiffusion/main'
include { BOLTZGEN     } from '../modules/local/boltzgen/main'
include { PROTEINMPNN  } from '../modules/local/proteinmpnn/main'
include { LIGANDMPNN   } from '../modules/local/ligandmpnn/main'
include { ALPHAFOLD    } from '../modules/local/alphafold/main'
include { ALPHAFOLD3   } from '../modules/local/alphafold3/main'
include { SUMMARISE_PREDICTION } from '../modules/local/summarise/main'

/*
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
    RUN MAIN WORKFLOW
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
*/

workflow FOLDFLOW {
    take:
    design_indices // channel: [ val(meta), val(design_idx), path(input_pdb) ]

    main:
    def ch_versions = channel.empty()

    // How much each tool contributes, from _num_outputs in its own YAML (see
    // configs/*.yaml). 0 switches a tool off: it is handed an empty channel and
    // never runs, while the other tool in its stage carries on.
    def n_rfdiffusion = ToolConfig.numOutputs(
        params.rfdiff_config_path, params.rfdiff_config_name, params.rfdiff_num_designs, 3)
    def n_boltzgen = ToolConfig.numOutputs(
        params.boltzgen_config_path, params.boltzgen_config_name, params.boltzgen_num_designs, 3)
    def n_proteinmpnn = ToolConfig.numOutputs(
        params.mpnn_config_path, params.mpnn_config_name, params.mpnn_num_sequences, 2)
    def n_ligandmpnn = ToolConfig.numOutputs(
        params.ligandmpnn_config_path, params.ligandmpnn_config_name,
        params.ligandmpnn_num_sequences, 2)
    def n_alphafold = ToolConfig.numOutputs(
        params.alphafold_config_path, params.alphafold_config_name,
        params.alphafold_num_predictions, 1)
    def n_alphafold3 = ToolConfig.numOutputs(
        params.alphafold3_config_path, params.alphafold3_config_name,
        params.alphafold3_num_predictions, 1)

    // Stamp each copy of design_indices with the tool-specific lineage before branching.
    // DSL2 channels can be consumed by multiple operators independently. The upstream
    // channel carries as many indices as the greediest backbone tool needs, so each
    // tool takes only the first n of them.
    def rfd_indices = design_indices
        .filter { meta, idx, pdb -> (idx as Integer) < n_rfdiffusion }
        .map { meta, idx, pdb ->
            tuple(meta + [lineage: "rfdiffusion_${(idx as Integer) + 1}"], idx, pdb)
        }
    def bg_indices = design_indices
        .filter { meta, idx, pdb -> (idx as Integer) < n_boltzgen }
        .map { meta, idx, pdb ->
            tuple(meta + [lineage: "boltzgen_${(idx as Integer) + 1}"], idx, pdb)
        }

    //
    // MODULE: RFdiffusion — backbone structure generation
    //
    RFDIFFUSION(rfd_indices)
    ch_versions = ch_versions.mix(RFDIFFUSION.out.versions)

    //
    // MODULE: BoltzGen — backbone structure generation (runs in parallel with RFdiffusion)
    //
    BOLTZGEN(bg_indices)
    ch_versions = ch_versions.mix(BOLTZGEN.out.versions)

    //
    // MODULE: ProteinMPNN - Design sequences for all generated backbones
    //
    // Shared backbone channel — all sequence design tools receive this.
    def ch_backbone_input = RFDIFFUSION.out.structures
        .mix(BOLTZGEN.out.structures)
        .join(
            RFDIFFUSION.out.fixed_regions.mix(BOLTZGEN.out.fixed_regions),
            by: 0
        )
        // Carry the backbone filename forward so every downstream product can name the
        // structure it descends from. Stamped after the join: adding it earlier would
        // make the two sides' meta maps differ and the join would match nothing.
        .map { meta, pdb, fixed ->
            tuple(meta + [backbone_file: pdb.name], pdb, fixed)
        }

    // ── SEQUENCE DESIGN STAGE ─────────────────────────────────────────────
    // Every tool receives ch_backbone_input and runs in parallel.
    // To add another sequence design tool:
    //   1. Add an include { NEWTOOL } line at the top of this file
    //   2. Call NEWTOOL(ch_backbone_input) below
    //   3. Mix its .out.sequences into ch_sequences
    //   4. Add a withName: 'NEWTOOL' block in conf/modules.config
    PROTEINMPNN(n_proteinmpnn > 0 ? ch_backbone_input : channel.empty())
    ch_versions = ch_versions.mix(PROTEINMPNN.out.versions.first())

    LIGANDMPNN(n_ligandmpnn > 0 ? ch_backbone_input : channel.empty())
    ch_versions = ch_versions.mix(LIGANDMPNN.out.versions.first())

    def ch_sequences = PROTEINMPNN.out.sequences
        .mix(LIGANDMPNN.out.sequences)
    // ──────────────────────────────────────────────────────────────────────

    // ── VALIDATION STAGE ──────────────────────────────────────────────────
    // Every structure predictor receives alphafold_input and runs in parallel.
    // To add another validation tool:
    //   1. Add an include { NEWTOOL } line at the top of this file
    //   2. Call NEWTOOL(alphafold_input) below
    //   3. Mix its .out.structures / .out.scores into ch_val_structures / ch_val_scores
    //   4. Add a withName: 'NEWTOOL' block in conf/modules.config
    def alphafold_input = ch_sequences
        .transpose()
        .map { meta, fasta ->
            def seq_meta = meta.clone()
            seq_meta.seq_id = fasta.baseName
            def matcher = (fasta.baseName =~ /^(.*_mpnn_\d+)_([^_]+)$/)
            if (matcher.find()) {
                seq_meta.lineage = matcher.group(1)
            }
            tuple(seq_meta, fasta)
        }
    
    ALPHAFOLD(n_alphafold > 0 ? alphafold_input : channel.empty())
    ch_versions = ch_versions.mix(ALPHAFOLD.out.versions.first())

    ALPHAFOLD3(n_alphafold3 > 0 ? alphafold_input : channel.empty())
    ch_versions = ch_versions.mix(ALPHAFOLD3.out.versions.first())

    def ch_val_structures = ALPHAFOLD.out.structures
        .mix(ALPHAFOLD3.out.structures)
    def ch_val_scores = ALPHAFOLD.out.scores
        .mix(ALPHAFOLD3.out.scores)
    // ──────────────────────────────────────────────────────────────────────

    // ── RUN SUMMARY ───────────────────────────────────────────────────────
    // One row per prediction: where it came from, how it scored, and where each
    // product on the chain is published. Built per prediction rather than in one
    // collecting task, because AlphaFold 2's filenames collide across sequences and
    // staging them all into a single task would clash.
    def ch_summary_input = ALPHAFOLD.out.structures
            .join(ALPHAFOLD.out.scores)
            .join(alphafold_input)
            .map { meta, structures, scores, fasta ->
                tuple(meta, 'alphafold', structures, scores, fasta)
            }
        .mix(
            ALPHAFOLD3.out.structures
                .join(ALPHAFOLD3.out.scores)
                .join(alphafold_input)
                .map { meta, structures, scores, fasta ->
                    tuple(meta, 'alphafold3', structures, scores, fasta)
                }
        )

    SUMMARISE_PREDICTION(ch_summary_input)
    ch_versions = ch_versions.mix(SUMMARISE_PREDICTION.out.versions.first())

    def summary_name = params.output_prefix ?: 'design'
    def ch_summary_csv = SUMMARISE_PREDICTION.out.row
        .collectFile(
            name: "${summary_name}_summary.csv",
            storeDir: "${params.outdir}/${summary_name}",
            keepHeader: true,
            skip: 1,
            sort: true
        )
    // ──────────────────────────────────────────────────────────────────────

    emit:
    summary_csv          = ch_summary_csv
    design_structures    = RFDIFFUSION.out.structures.mix(BOLTZGEN.out.structures)
    design_fixed_regions = RFDIFFUSION.out.fixed_regions.mix(BOLTZGEN.out.fixed_regions)
    mpnn_sequences       = ch_sequences
    alphafold_structures = ch_val_structures
    alphafold_scores     = ch_val_scores
    versions             = ch_versions
}

/*
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
    THE END
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
*/
