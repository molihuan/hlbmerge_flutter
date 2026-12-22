import 'package:freezed_annotation/freezed_annotation.dart';

part 'sync_preset_state.freezed.dart';

@freezed
abstract class SyncPresetState with _$SyncPresetState {
  const SyncPresetState._();

  const factory SyncPresetState({
    //是否单一输出目录
    @Default(false) bool checkSingleOutputPath,
    //导出时添加序号
    @Default(false) bool checkExportAddIndex,
    //导出弹幕文件
    @Default(false) bool checkExportDanmakuFile,
    //导出时嵌入视频封面缩略图
    @Default(true) bool checkEmbedCoverThumbnail,
    String? errMsg,
  }) = _SyncPresetState;
}
