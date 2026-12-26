
(function(){
  'use strict';
  var STATUS_LABELS = {
    submitted:'送信済み',
    under_review:'検討中',
    accepted:'採用',
    rejected:'不採用'
  };
  var pendingSubmissionKey = null;
  var cachedSubmissions = [];

  function byId(id){ return document.getElementById(id); }
  function translate(value){
    return typeof window.kredoTranslateDynamic === 'function'
      ? window.kredoTranslateDynamic(value)
      : String(value == null ? '' : value);
  }
  function currentClient(){
    try { return typeof supabaseClient !== 'undefined' ? supabaseClient : null; }
    catch(e){ return null; }
  }
  function currentPlayerReady(){
    try { return typeof isAuthenticatedPlayer === 'function' && isAuthenticatedPlayer() && !!currentClient(); }
    catch(e){ return false; }
  }
  function setMessage(message,type){
    var box=byId('quizSubmissionMessage');
    if(!box)return;
    box.textContent=translate(message||'');
    box.className='quiz-submission-message'+(message?' show '+(type||'info'):'');
  }
  function makeSubmissionKey(){
    if(window.crypto && typeof window.crypto.randomUUID==='function') return window.crypto.randomUUID();
    var bytes=new Uint8Array(16);
    window.crypto.getRandomValues(bytes);
    bytes[6]=(bytes[6]&15)|64;
    bytes[8]=(bytes[8]&63)|128;
    var hex=Array.from(bytes).map(function(x){return x.toString(16).padStart(2,'0');}).join('');
    return hex.slice(0,8)+'-'+hex.slice(8,12)+'-'+hex.slice(12,16)+'-'+hex.slice(16,20)+'-'+hex.slice(20);
  }
  function formatDate(value){
    if(!value)return translate('日時未設定');
    var date=new Date(value);
    if(Number.isNaN(date.getTime()))return translate('日時未設定');
    return new Intl.DateTimeFormat((localStorage.getItem('kredoLanguage')==='en'?'en-US':localStorage.getItem('kredoLanguage')==='vi'?'vi-VN':'ja-JP'),{year:'numeric',month:'2-digit',day:'2-digit',hour:'2-digit',minute:'2-digit'}).format(date);
  }
  function appendText(parent,tag,className,text){
    var el=document.createElement(tag);
    if(className)el.className=className;
    el.textContent=String(text==null?'':text);
    parent.appendChild(el);
    return el;
  }
  function appendLabel(parent,tag,className,text){
    return appendText(parent,tag,className,translate(text));
  }
  function makeStatus(status){
    var span=document.createElement('span');
    span.className='quiz-submission-status '+status;
    span.textContent=translate(STATUS_LABELS[status]||'状態確認中');
    return span;
  }
  function renderHistory(target,rows,limit){
    if(!target)return;
    target.replaceChildren();
    var items=Array.isArray(rows)?rows:[];
    if(limit)items=items.slice(0,limit);
    if(!items.length){
      appendLabel(target,'div','quiz-submission-history-meta','まだクイズ投稿はありません。');
      return;
    }
    items.forEach(function(item){
      var card=document.createElement('div');
      card.className='quiz-submission-history-item';
      var top=document.createElement('div');
      top.className='quiz-submission-history-top';
      appendText(top,'strong','',item.question||translate('問題文なし'));
      top.appendChild(makeStatus(item.status));
      card.appendChild(top);
      var choiceText=item.choices&&item.choices.length===4?'4択あり（+'+(Number(item.points_awarded)||2)+'pt）':'4択なし（+2pt）';
      appendText(card,'div','quiz-submission-history-meta',formatDate(item.created_at)+'｜'+(item.credo_item||translate('クレド未設定'))+'｜'+translate(choiceText));
      if(item.review_comment){var comment=appendText(card,'div','quiz-submission-history-comment',translate('審査コメント：')+item.review_comment);}
      target.appendChild(card);
    });
  }
  function renderSummary(rows){
    var count=byId('quizSubmissionSummaryCount');
    var latest=byId('quizSubmissionSummaryLatest');
    var items=Array.isArray(rows)?rows:[];
    if(count)count.textContent=translate('投稿 ')+items.length+translate(' 件');
    if(latest){
      latest.textContent=items.length
        ? translate('最新の投稿：')+translate(STATUS_LABELS[items[0].status]||'確認中')+'｜'+formatDate(items[0].created_at)
        : '投稿後の審査状況をここで確認できます。';
    }
    renderHistory(byId('quizSubmissionSummaryRecent'),items,2);
  }
  async function loadMyQuizSubmissions(){
    if(!currentPlayerReady()){
      cachedSubmissions=[];
      renderSummary([]);
      renderHistory(byId('quizSubmissionHistory'),[]);
      return [];
    }
    var result=await currentClient().rpc('kredo_user_list_quiz_submissions');
    if(result.error)throw result.error;
    cachedSubmissions=Array.isArray(result.data)?result.data:[];
    renderSummary(cachedSubmissions);
    renderHistory(byId('quizSubmissionHistory'),cachedSubmissions);
    return cachedSubmissions;
  }

  window.openQuizSubmissionScreen=function(){
    if(!currentPlayerReady()){
      if(typeof openAccount==='function')openAccount();
      else window.alert(translate('クイズ投稿にはログインが必要です。'));
      return;
    }
    if(typeof show==='function')show('quizSubmission');
    var navMy=byId('navMy');
    if(navMy)navMy.classList.add('active');
    setMessage('','info');
    if(!pendingSubmissionKey)pendingSubmissionKey=makeSubmissionKey();
    loadMyQuizSubmissions().catch(function(error){
      setMessage('投稿履歴を読み込めませんでした：'+(error.message||'通信エラー'),'error');
    });
  };

  window.submitQuizSubmission=async function(event){
    event.preventDefault();
    if(!currentPlayerReady()){
      setMessage('投稿するにはログインしてください。','error');
      return;
    }
    var credo=byId('quizSubmissionCredo').value.trim();
    var question=byId('quizSubmissionQuestion').value.trim();
    var explanation=byId('quizSubmissionExplanation').value.trim();
    var choices=['A','B','C','D'].map(function(letter){return byId('quizSubmissionChoice'+letter).value.trim();});
    var anyChoice=choices.some(function(value){return value.length>0;});
    var allChoices=choices.every(function(value){return value.length>0;});
    var answerValue=byId('quizSubmissionCorrect').value;
    if(anyChoice&&!allChoices){
      setMessage('4択を入力する場合は、A〜Dのすべてを入力してください。4択なしで投稿することもできます。','error');
      return;
    }
    if(allChoices&&answerValue===''){
      setMessage('4択を完成させる場合は、正解も選択してください。','error');
      return;
    }
    if(!allChoices&&answerValue!==''){
      setMessage('正解の指定は、4択をすべて入力した場合に行ってください。','error');
      return;
    }
    var button=byId('quizSubmissionSubmit');
    button.disabled=true;
    setMessage('投稿を送信しています…','info');
    if(!pendingSubmissionKey)pendingSubmissionKey=makeSubmissionKey();
    try{
      var response=await currentClient().rpc('kredo_submit_quiz_idea',{
        p_submission_key:pendingSubmissionKey,
        p_credo_item:credo,
        p_question:question,
        p_answer_explanation:explanation,
        p_choices:allChoices?choices:null,
        p_correct_option:allChoices?Number(answerValue):null
      });
      if(response.error)throw response.error;
      var result=Array.isArray(response.data)?response.data[0]:response.data;
      var successMessage;
      if(result&&result.duplicate){
        successMessage='この投稿はすでに受け付けられています。ポイントの二重付与はありません。';
      }else{
        var earned=Number(result&&result.points_awarded)||2;
        successMessage='クイズを投稿しました！ +'+earned+' pt を付与しました。'+(allChoices?'（4択完成 +1pt を含みます）':'')+'\nマイページから審査状況を確認できます。';
      }
      byId('quizSubmissionForm').reset();
      pendingSubmissionKey=null;
      setMessage(successMessage,'success');
      try{
        await loadMyQuizSubmissions();
      }catch(historyError){
        setMessage(successMessage+'\n投稿は受け付け済みですが、履歴の再読み込みに失敗しました。マイページから再読み込みしてください。','success');
      }
    }catch(error){
      setMessage('投稿できませんでした：'+(error.message||'通信エラー')+'\n入力内容は残しています。再送信できます。','error');
    }finally{
      button.disabled=false;
    }
  };

  var previousOpenMyPage=window.openMyPage;
  window.openMyPage=function(){
    if(typeof previousOpenMyPage==='function')previousOpenMyPage();
    if(currentPlayerReady()){
      loadMyQuizSubmissions().catch(function(error){
        var latest=byId('quizSubmissionSummaryLatest');
        if(latest)latest.textContent=translate('投稿履歴を読み込めませんでした。');
        console.warn('Quiz submission history could not be loaded:',error);
      });
    }else{
      renderSummary([]);
    }
  };

  document.addEventListener('DOMContentLoaded',function(){
    var form=byId('quizSubmissionForm');
    if(form)form.addEventListener('submit',window.submitQuizSubmission);
  });
})();
