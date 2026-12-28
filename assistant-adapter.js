window.CDLAssistantAdapter={
 db:()=>db,
 auth:async()=>{const {data}=await db.auth.getUser();return data.user&&profile?.active?{userId:data.user.id}:null},
 context:()=>({module:'obz',centerId:current?.id||null,lineId:editing?.id||null,lines:lines.map(x=>({id:x.id,description:x.description}))}),
 applyDraft:async(module,fields,context)=>{
  if(module!=='obz')throw new Error('Abra o Portal CDL para criar demandas, ideias ou compras.');
  if(context.centerId!==current?.id)throw new Error('O pacote mudou. Gere novamente a proposta.');
  const line=lines.find(x=>x.id===context.lineId);if(!line)throw new Error('Selecione uma rubrica do pacote atual.');
  if(editing&&!document.getElementById('editor').classList.contains('hidden')){
   const dirty=$('justification').value!==(editing.justification||'')||$('alternative').value!==(editing.alternative||'')||$('rubricDescription').value!==editing.description||[...$('months').querySelectorAll('input')].some((x,i)=>Number(x.value)!==Number(editing.months?.[i]||0));
   if(dirty&&!confirm('Há alterações não salvas no editor. Abrir a proposta e substituir esses campos?'))throw new Error('Proposta mantida sem substituir o editor.');
  }
  editLine(line);if(editing?.id!==line.id||!canEditRubric())throw new Error('Esta rubrica não está disponível para edição na etapa atual.');
  if(fields.justification)$('justification').value=fields.justification;
  if(fields.alternative)$('alternative').value=fields.alternative;
  notice('Proposta preparada com auxílio de IA. Revise a justificativa e a alternativa e clique em Salvar análise.');
 }
};
