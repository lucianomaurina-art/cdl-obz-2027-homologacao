const assistantObzMapping={justification:'#justification',alternative:'#alternative'};
window.CDLAssistantAdapter={
 db:()=>db,
 auth:async()=>{if(!db)return null;const {data}=await db.auth.getUser();return data.user&&profile?.active?{userId:data.user.id}:null},
 context:()=>({module:'obz',centerId:current?.id||null,lineId:editing?.id||null,lines:lines.map(x=>({id:x.id,description:x.description}))}),
 begin:async(module,context)=>{
  if(module!=='obz')throw new Error('Abra o Portal CDL para criar demandas, ideias ou compras.');
  if(context.centerId!==current?.id)throw new Error('O pacote mudou. Selecione novamente a rubrica.');
  const line=lines.find(x=>x.id===context.lineId);if(!line)throw new Error('Selecione uma rubrica do pacote atual.');
  const visible=!$('editor').classList.contains('hidden');
  if(editing&&visible&&editing.id!==line.id)throw new Error('Feche ou salve a rubrica em edição antes de iniciar outra tarefa.');
  if(!visible||editing?.id!==line.id)editLine(line);
  if(editing?.id!==line.id||!canEditRubric())throw new Error('Esta rubrica não está disponível para edição na etapa atual.');
  if(!$('editForm').dataset.assistantToken)$('editForm').dataset.assistantToken=crypto.randomUUID();
  return window.CDLAssistantForms.snapshot($('editForm'),assistantObzMapping);
 },
 snapshot:async()=>window.CDLAssistantForms.snapshot($('editor').classList.contains('hidden')?null:$('editForm'),assistantObzMapping),
 applyDraft:async(module,fields,context)=>{
  if(module!=='obz'||context.centerId!==current?.id||context.lineId!==editing?.id||context.formToken!==$('editForm').dataset.assistantToken)throw new Error('A rubrica mudou. Inicie uma nova tarefa.');
  if(!canEditRubric())throw new Error('Rubrica indisponível para edição.');
  return window.CDLAssistantForms.apply($('editForm'),assistantObzMapping,fields);
 },
 focusReview:async()=>window.CDLAssistantForms.focusReview($('editForm'))
};
