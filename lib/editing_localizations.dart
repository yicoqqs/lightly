import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

class EditingLocalizationsDelegate
    extends LocalizationsDelegate<MaterialLocalizations> {
  const EditingLocalizationsDelegate();

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<MaterialLocalizations> load(Locale locale) =>
      SynchronousFuture(const _EditingLabels());

  @override
  bool shouldReload(EditingLocalizationsDelegate old) => false;
}

class _EditingLabels extends DefaultMaterialLocalizations {
  const _EditingLabels();

  @override
  String get cutButtonLabel => '剪切';
  @override
  String get copyButtonLabel => '复制';
  @override
  String get pasteButtonLabel => '粘贴';
  @override
  String get selectAllButtonLabel => '全选';
  @override
  String get deleteButtonTooltip => '删除';
  @override
  String get lookUpButtonLabel => '查询';
  @override
  String get searchWebButtonLabel => '搜索网页';
  @override
  String get shareButtonLabel => '分享';
  @override
  String get scanTextButtonLabel => '识别文字';
}
