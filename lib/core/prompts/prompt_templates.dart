import '../llm/llm_types.dart';
import 'prompt_library.dart';
import 'prompt_limits.dart';

/// 系统提示词装配器：全部模板经 [PromptLibraryState] 解析（自动支持开发者覆写）。
abstract final class PromptTemplates {
  static List<LLMMessage> continueWriting({
    required PromptLibraryState library,
    required String renderedContext,
    required int wordTarget,
    String? staticContext,
    List<String?> invariantExtras = const [],
    String? extra,
  }) {
    final system = _composeSystem(
      library.resolvedText(PromptID.continueWriting),
      invariantExtras: invariantExtras,
      staticContext: staticContext,
    );
    final suffix = (extra != null && extra.trim().isNotEmpty)
        ? '附加要求：${extra.trim()}'
        : '';
    final user = '$renderedContext\n\n请续写约 $wordTarget 字。$suffix';
    return [
      LLMMessage(role: LLMRole.system, content: system, cacheControl: true),
      LLMMessage(role: LLMRole.user, content: user),
    ];
  }

  static List<LLMMessage> writing({
    required PromptLibraryState library,
    required String renderedContext,
    required int wordTarget,
    String? staticContext,
    List<String?> invariantExtras = const [],
    String? extra,
  }) {
    final system = _composeSystem(
      library.resolvedText(PromptID.writing),
      invariantExtras: invariantExtras,
      staticContext: staticContext,
    );
    final suffix = (extra != null && extra.trim().isNotEmpty)
        ? '附加要求：${extra.trim()}'
        : '';
    final user = '$renderedContext\n\n请撰写约 $wordTarget 字的完整章节。$suffix';
    return [
      LLMMessage(role: LLMRole.system, content: system, cacheControl: true),
      LLMMessage(role: LLMRole.user, content: user),
    ];
  }

  static List<LLMMessage> rewrite({
    required PromptLibraryState library,
    required String mode,
    required String selection,
    String? instruction,
    String? styleCard,
  }) {
    var system = mode == '去AI味'
        ? library.resolvedText(PromptID.antiAIFlavor)
        : PromptLibraryState.render(
            library.resolvedText(PromptID.rewrite),
            {'mode': mode},
          );
    if (styleCard != null && styleCard.isNotEmpty) {
      system = '$system\n\n$styleCard';
    }
    final req = (instruction != null && instruction.trim().isNotEmpty)
        ? instruction.trim()
        : '无额外要求';
    final user = '【原文】\n$selection\n\n【要求】\n$req';
    return [
      LLMMessage(role: LLMRole.system, content: system),
      LLMMessage(role: LLMRole.user, content: user),
    ];
  }

  static List<LLMMessage> summarize({
    required PromptLibraryState library,
    required String content,
    required String title,
    List<String> existingCharacters = const [],
    List<String> openForeshadowings = const [],
    List<String> existingRelations = const [],
  }) {
    final system = library.resolvedText(PromptID.summarize);
    final user = StringBuffer();
    if (existingCharacters.isNotEmpty) {
      user.writeln('【已有角色列表（用于姓名对齐，未出场勿填）】');
      user.writeln(existingCharacters.join('、'));
      user.writeln();
    }
    if (existingRelations.isNotEmpty) {
      user.writeln('【已有主要人物关系（仅在关系发生实质变化时填入 relationship_deltas）】');
      for (final r in existingRelations.take(20)) {
        user.writeln('- $r');
      }
      user.writeln();
    }
    if (openForeshadowings.isNotEmpty) {
      user.writeln('【当前未回收伏笔清单（仅当本章明确回收时填入 resolved_foreshadowing_titles）】');
      for (final f in openForeshadowings.take(25)) {
        user.writeln('- $f');
      }
      user.writeln();
    }
    user.write('【$title】\n$content');
    return [
      LLMMessage(role: LLMRole.system, content: system, cacheControl: true),
      LLMMessage(role: LLMRole.user, content: user.toString()),
    ];
  }

  static List<LLMMessage> factReview({
    required PromptLibraryState library,
    required String truthArchive,
    required String chapterTitle,
    required String draftContent,
  }) {
    var system = library.resolvedText(PromptID.factReview);
    if (truthArchive.trim().isNotEmpty) {
      system = '$system\n\n【真相档案】\n${truthArchive.trim()}';
    }
    final user = '【待审章节：$chapterTitle】\n$draftContent';
    return [
      LLMMessage(role: LLMRole.system, content: system, cacheControl: true),
      LLMMessage(role: LLMRole.user, content: user),
    ];
  }

  /// 基于 [factReview] 首轮对话接续多轮定点勘误，保持 `[0]` 与 `[1]` 字节级一致以最大化复用 KV Cache。
  static List<LLMMessage> factReviewFixFollowUp({
    required List<LLMMessage> reviewMessages,
    required String reviewAssistantReply,
    required String issuesChecklist,
  }) {
    return [
      ...reviewMessages,
      LLMMessage(role: LLMRole.assistant, content: reviewAssistantReply),
      LLMMessage(
        role: LLMRole.user,
        content: '''请严格依据上述已确认的【真相档案】与审稿问题，针对下列待修复项执行定点最小化勘误：
$issuesChecklist
要求：
1. 只做定点最小化修改以消除上述设定/时间线/连续性/人设/逻辑矛盾；
2. 未涉及矛盾的段落、文风、对话语气、节奏与篇幅必须最大限度原样保留，严禁借机重写整章；
3. 修复后不得引入新的设定冲突或信息壁垒穿帮；
4. 只输出修复后的完整章节正文，不要重复章节标题，不要解释或前后对照。''',
      ),
    ];
  }

  static List<LLMMessage> factReviewFix({
    required String truthArchive,
    required String chapterTitle,
    required String draftContent,
    required String issuesChecklist,
  }) {
    final system = '''你是长篇小说的精准勘误编辑。你会收到【真相档案】、【待修订章节正文】与【待修复事实问题清单】。
严格遵守：
1. 只做定点最小化修改来消除【待修复事实问题清单】中的设定/时间线/连续性/人设/逻辑矛盾；
2. 未涉及矛盾的段落、文风、对话语气、节奏与篇幅必须最大限度原样保留，严禁借机重写整章或改变原有情节走向；
3. 修复后不得引入新的设定冲突或信息壁垒穿帮；
4. 只输出修复后的完整章节正文，不要在开头重复章节标题，不要解释、批注或前后对照表。

【真相档案】
${truthArchive.trim()}''';
    final user = '''【待修复事实问题清单】
$issuesChecklist

【待修订章节正文（$chapterTitle）】
$draftContent''';
    return [
      LLMMessage(role: LLMRole.system, content: system),
      LLMMessage(role: LLMRole.user, content: user),
    ];
  }

  static List<LLMMessage> creationClarify({
    required PromptLibraryState library,
    required String brief,
    required String qaHistory,
    String? supplement,
    String? sourceContext,
  }) {
    final system = _appendSupplement(
      library.resolvedText(PromptID.creationClarify),
      supplement,
    );
    final user = StringBuffer('【创意】\n$brief');
    if (qaHistory.trim().isNotEmpty) {
      user.write('\n\n【此前问答】\n${qaHistory.trim()}');
    }
    _appendSourceContext(
      user,
      sourceContext: sourceContext,
      withAdherenceQuestion: true,
    );
    return [
      LLMMessage(role: LLMRole.system, content: system),
      LLMMessage(role: LLMRole.user, content: user.toString()),
    ];
  }

  static List<LLMMessage> creationStructure({
    required PromptLibraryState library,
    required String brief,
    required String qaHistory,
    String? feedback,
    String? supplement,
    String? sourceContext,
  }) {
    final system = _appendSupplement(
      library.resolvedText(PromptID.creationStructure),
      supplement,
    );
    final user = StringBuffer('【创意】\n$brief');
    if (qaHistory.trim().isNotEmpty) {
      user.write('\n\n【问答记录】\n${qaHistory.trim()}');
    }
    if (feedback != null && feedback.trim().isNotEmpty) {
      user.write('\n\n【修改意见】\n${feedback.trim()}');
    }
    _appendSourceContext(
      user,
      sourceContext: sourceContext,
      withAdherenceQuestion: false,
    );
    return [
      LLMMessage(role: LLMRole.system, content: system),
      LLMMessage(role: LLMRole.user, content: user.toString()),
    ];
  }

  static List<LLMMessage> creationFoundation({
    required PromptLibraryState library,
    required String brief,
    required String qaHistory,
    required String structureJson,
    String? feedback,
    String? supplement,
    String? sourceContext,
  }) {
    final system = _appendSupplement(
      library.resolvedText(PromptID.creationFoundation),
      supplement,
    );
    final user = StringBuffer('【创意】\n$brief');
    if (qaHistory.trim().isNotEmpty) {
      user.write('\n\n【问答记录】\n${qaHistory.trim()}');
    }
    user.write('\n\n【已确认的卷章结构】\n$structureJson');
    if (feedback != null && feedback.trim().isNotEmpty) {
      user.write('\n\n【修改意见】\n${feedback.trim()}');
    }
    _appendSourceContext(
      user,
      sourceContext: sourceContext,
      withAdherenceQuestion: false,
    );
    return [
      LLMMessage(role: LLMRole.system, content: system),
      LLMMessage(role: LLMRole.user, content: user.toString()),
    ];
  }

  static List<LLMMessage> creationVolumeBatch({
    required PromptLibraryState library,
    required String context,
    required List<String> targets,
    String? staticContext,
    String? supplement,
  }) {
    final baseSystem = _appendSupplement(
      library.resolvedText(PromptID.creationVolumeBatch),
      supplement,
    );
    final system = (staticContext != null && staticContext.trim().isNotEmpty)
        ? '$baseSystem\n\n${staticContext.trim()}'
        : baseSystem;
    final list = [
      for (var i = 0; i < targets.length; i++) '${i + 1}. ${targets[i]}',
    ].join('\n');
    final user = context.trim().isEmpty
        ? '【本批待生成卷】\n$list'
        : '【本批上下文】\n$context\n\n【本批待生成卷】\n$list';
    return [
      LLMMessage(role: LLMRole.system, content: system, cacheControl: true),
      LLMMessage(role: LLMRole.user, content: user),
    ];
  }

  static List<LLMMessage> creationChapterNames({
    required PromptLibraryState library,
    required String context,
    String? supplement,
  }) {
    final system = _appendSupplement(
      library.resolvedText(PromptID.creationChapterNames),
      supplement,
    );
    final user = '【作品背景】\n$context\n\n请根据目标卷名与本章数，输出该卷全部章节标题。';
    return [
      LLMMessage(role: LLMRole.system, content: system, cacheControl: true),
      LLMMessage(role: LLMRole.user, content: user),
    ];
  }

  static List<LLMMessage> creationChapterBatch({
    required PromptLibraryState library,
    required String context,
    required List<String> targets,
    String? staticContext,
    String? supplement,
  }) {
    final baseSystem = _appendSupplement(
      library.resolvedText(PromptID.creationChapterBatch),
      supplement,
    );
    final system = (staticContext != null && staticContext.trim().isNotEmpty)
        ? '$baseSystem\n\n${staticContext.trim()}'
        : baseSystem;
    final list = [
      for (var i = 0; i < targets.length; i++) '${i + 1}. ${targets[i]}',
    ].join('\n');
    final user = context.trim().isEmpty
        ? '【本批待生成章节】\n$list'
        : '【本批上下文】\n$context\n\n【本批待生成章节】\n$list';
    return [
      LLMMessage(role: LLMRole.system, content: system, cacheControl: true),
      LLMMessage(role: LLMRole.user, content: user),
    ];
  }

  static List<LLMMessage> creationRevise({
    required PromptLibraryState library,
    required String blueprintJson,
    required String feedback,
    String? supplement,
  }) {
    final system = _appendSupplement(
      library.resolvedText(PromptID.creationRevise),
      supplement,
    );
    final user = '【当前蓝图】\n$blueprintJson\n\n【修改意见】\n$feedback';
    return [
      LLMMessage(role: LLMRole.system, content: system),
      LLMMessage(role: LLMRole.user, content: user),
    ];
  }

  static String writingAssistantSystem({
    required PromptLibraryState library,
    required String title,
    required String synopsis,
    String? styleGuide,
    String? styleCard,
  }) {
    final template = library.resolvedText(PromptID.writingAssistant);
    final buf = StringBuffer(
      PromptLibraryState.render(template, {'title': title}),
    );
    final cappedSynopsis = _tailCapped(synopsis);
    if (cappedSynopsis.isNotEmpty) {
      buf.write('\n作品梗概：$cappedSynopsis');
    }
    if (styleGuide != null && styleGuide.trim().isNotEmpty) {
      final cappedStyle = _tailCapped(styleGuide);
      if (cappedStyle.isNotEmpty) {
        buf.write('\n风格约束：$cappedStyle');
      }
    }
    if (styleCard != null && styleCard.isNotEmpty) {
      buf.write('\n$styleCard');
    }
    return buf.toString();
  }

  static List<LLMMessage> outline({
    required PromptLibraryState library,
    required String systemId,
    required String renderedContext,
    String? instruction,
  }) {
    final system = library.resolvedText(systemId);
    final user = StringBuffer(
      renderedContext.isEmpty ? '（暂无可用背景信息，请基于常识规划）' : renderedContext,
    );
    if (instruction != null && instruction.trim().isNotEmpty) {
      user.write('\n\n【附加要求】\n${instruction.trim()}');
    }
    return [
      LLMMessage(role: LLMRole.system, content: system),
      LLMMessage(role: LLMRole.user, content: user.toString()),
    ];
  }

  /// 动态注入（R18/风格卡/去AI味/读写协议/附加指令）先占用输入预算，剩余额度再交给上下文装配
  static int adjustedInputBudget(int base, List<String?> injections) {
    final used = injections.fold<int>(0, (sum, s) => sum + (s?.length ?? 0));
    return (base - used).clamp(0, base);
  }

  /// 把附加指令并入首条 system；无 system 则插入为首条；空白原样返回
  static List<LLMMessage> applyingExtra(
    String? extra,
    List<LLMMessage> messages,
  ) {
    final trimmed = extra?.trim();
    if (trimmed == null || trimmed.isEmpty) return messages;
    final result = List<LLMMessage>.from(messages);
    if (result.isNotEmpty && result.first.role == LLMRole.system) {
      result[0] = LLMMessage(
        role: LLMRole.system,
        content: '${result.first.content}\n\n$trimmed',
        cacheControl: result.first.cacheControl,
      );
    } else {
      result.insert(0, LLMMessage(role: LLMRole.system, content: trimmed));
    }
    return result;
  }

  static String _composeSystem(
    String baseSystem, {
    List<String?> invariantExtras = const [],
    String? staticContext,
  }) {
    final parts = <String>[
      if (baseSystem.isNotEmpty) baseSystem,
      for (final extra in invariantExtras)
        if (extra != null && extra.trim().isNotEmpty) extra.trim(),
      if (staticContext != null && staticContext.trim().isNotEmpty)
        staticContext.trim(),
    ];
    return parts.join('\n\n');
  }

  static String _appendSupplement(String system, String? supplement) {
    final trimmed = supplement?.trim();
    if (trimmed == null || trimmed.isEmpty) return system;
    return '$system\n\n$trimmed';
  }

  static void _appendSourceContext(
    StringBuffer user, {
    required String? sourceContext,
    required bool withAdherenceQuestion,
  }) {
    final trimmed = sourceContext?.trim();
    if (trimmed == null || trimmed.isEmpty) return;
    if (withAdherenceQuestion) {
      user.write('''

【同人创作要求】
本作是基于下方原作档案创作的同人。请先向用户确认同人遵守度：严格原作线（情节/结局/人物状态遵循原作）/ IF 分歧线（自选分歧点改写原作走向）/ 仅借设定（只借世界观与人物，自由展开）。
写作时人物言行/能力/关系不得 OOC，原作已确立的事实不可改写，时间线必须合法。''');
    }
    user.write('\n\n【原作档案】\n$trimmed');
  }

  static String _tailCapped(
    String text, {
    int limit = PromptLimits.requiredFieldCap,
  }) {
    final trimmed = text.trim();
    if (trimmed.length <= limit) return trimmed;
    return '……${trimmed.substring(trimmed.length - limit)}';
  }
}
