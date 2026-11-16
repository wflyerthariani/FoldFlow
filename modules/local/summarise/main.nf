process SUMMARISE_PREDICTION {
    tag "${meta.seq_id ?: meta.id}_${predictor}"
    label 'process_single'

    // Pure Python over files this pipeline already produced: no container, no GPU.
    conda "${moduleDir}/environment.yml"

    input:
    tuple val(meta), val(predictor), path(structures), path(scores), path(sequence)

    output:
    path "row.csv", emit: row
    path "versions.yml", emit: versions

    when:
    task.ext.when == null || task.ext.when

    script:
    def helper_dir = params.helper_dir ?: "${projectDir}/bin"
    // The meta map travels as JSON so the script sees the lineage and the backbone
    // filename exactly as the workflow recorded them.
    def meta_json = groovy.json.JsonOutput.toJson(meta)
    // A process emitting one file gives a scalar path, several give a list; normalise
    // both before building the command line.
    def asList = { it == null ? [] : (it instanceof List ? it : [it]) }
    def structure_list = asList(structures)
    def score_list = asList(scores)
    def structure_args = structure_list ? "--structures ${structure_list.join(' ')}" : ''
    def score_args = score_list ? "--scores ${score_list.join(' ')}" : ''
    def sequence_args = sequence ? "--sequence ${sequence}" : ''

    """
    python3 ${helper_dir}/summarise_prediction.py \\
        --meta '${meta_json}' \\
        --predictor ${predictor} \\
        ${structure_args} \\
        ${score_args} \\
        ${sequence_args} \\
        --outdir '${params.outdir}' \\
        --output row.csv

    cat <<-END_VERSIONS > versions.yml
    "${task.process}":
        python: \$(python3 --version 2>&1 | sed 's/Python //g')
    END_VERSIONS
    """

    stub:
    def helper_dir = params.helper_dir ?: "${projectDir}/bin"
    def meta_json = groovy.json.JsonOutput.toJson(meta)
    def asList = { it == null ? [] : (it instanceof List ? it : [it]) }
    def structure_list = asList(structures)
    def score_list = asList(scores)
    def structure_args = structure_list ? "--structures ${structure_list.join(' ')}" : ''
    def score_args = score_list ? "--scores ${score_list.join(' ')}" : ''
    def sequence_args = sequence ? "--sequence ${sequence}" : ''

    // The real script is run here too. Stub inputs are empty files, so the score and
    // sequence columns come out blank, but the ancestry and the product paths are
    // genuine - which is what makes a stub run a meaningful check of this module.
    """
    python3 ${helper_dir}/summarise_prediction.py \\
        --meta '${meta_json}' \\
        --predictor ${predictor} \\
        ${structure_args} \\
        ${score_args} \\
        ${sequence_args} \\
        --outdir '${params.outdir}' \\
        --output row.csv

    cat <<-END_VERSIONS > versions.yml
    "${task.process}":
        python: 3.11.0
    END_VERSIONS
    """
}
