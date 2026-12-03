import { CadError } from './errors.js';
import { compileTemplate, type PatternGeneration, type PatternInput, type SourcePoint, type TemplateDefinition } from './pattern.js';
import type { FormulaDefinition } from './formulas.js';

export interface PointGrade {
  readonly pieceId: string;
  readonly point: SourcePoint;
  readonly dxMm: number;
  readonly dyMm: number;
}

export interface GradePlan {
  readonly template: { readonly id: string; readonly version: number };
  readonly baseSize: string;
  readonly source: string;
  readonly sizes: readonly { readonly label: string; readonly deltas: readonly PointGrade[] }[];
}

/** Grade drawings from a base input using explicit per-size point displacements. */
export function evaluateGradePlan(template: TemplateDefinition, base: PatternInput, plan: GradePlan) {
  const labels = new Set([plan.baseSize]);
  if (plan.template.id !== template.id || plan.template.version !== template.version || !plan.baseSize.trim() ||
    !plan.source.trim() || plan.sizes.length < 1 || plan.sizes.length > 16 || base.overrides?.length) {
    throw new CadError('INVALID_INPUT', 'Grade plans require a matching template version, source and unmodified base size.');
  }
  const generate = (definition: TemplateDefinition): PatternGeneration => compileTemplate(definition).createSession().generate(base);
  const output = [{ label:plan.baseSize, pattern:generate(template) }];
  for (const size of plan.sizes) {
    if (!size.label.trim() || labels.has(size.label) || !size.deltas.length || size.deltas.length > 64) {
      throw new CadError('INVALID_INPUT', 'Each size requires a unique label and bounded point displacements.');
    }
    labels.add(size.label);
    const formulas: FormulaDefinition[] = [...template.formulas];
    const used = new Set([...template.formulas, ...template.measurements, ...template.parameters].map(({id})=>id));
    const replacements = new Map<string, SourcePoint>();
    for (const [i,delta] of size.deltas.entries()) {
      const {pieceId,point,dxMm,dyMm}=delta;
      const key=[pieceId,...point].join('/');
      if (replacements.has(key) || !template.pieces.some(({id})=>id===pieceId) ||
        ![dxMm,dyMm].every((amount)=>Number.isFinite(amount)&&Math.abs(amount)<=100)) {
        throw new CadError('INVALID_INPUT', 'Grade displacement is duplicated, out of bounds or refers to an unknown piece.',pieceId);
      }
      const refs=point.map((ref,axis)=>{
        let id='grade_'+i+'_'+axis;
        while (used.has(id)) id+='x';
        used.add(id);
        formulas.push({id,purpose:'Apply a size-specific point displacement.',source:plan.source,
          expression:{op:'add',args:[{ref},{literal:axis===0?dxMm:dyMm}]}});
        return id;
      }) as [string,string];
      replacements.set(key,refs);
    }
    const referenced=new Set<string>();
    const pieces=template.pieces.map((piece)=>{
      const change=(point:SourcePoint):SourcePoint=>{
        const key=[piece.id,...point].join('/');
        const replacement=replacements.get(key);
        if (replacement) referenced.add(key);
        return replacement??point;
      };
      return {...piece,start:change(piece.start),edges:piece.edges.map((edge)=>{
        const controls=edge.controls;
        return {...edge,to:change(edge.to),controls:controls?.length===1?[change(controls[0])]
          :controls?.length===2?[change(controls[0]),change(controls[1])]:undefined};
      }),grainline:[change(piece.grainline[0]),change(piece.grainline[1])],
      darts:piece.darts?.map((dart)=>({...dart,apex:change(dart.apex),legs:[change(dart.legs[0]),change(dart.legs[1])]}))} satisfies TemplateDefinition['pieces'][number];
    });
    if (referenced.size!==replacements.size) throw new CadError('INVALID_INPUT','A grade rule targets an undeclared piece point.');
    output.push({label:size.label,pattern:generate({...template,pieces,formulas})});
  }
  return output;
}
