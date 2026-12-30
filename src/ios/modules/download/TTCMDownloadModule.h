/*
 * TTCustomMod - Module 4: Watermark-Free Video & Photo Carousel Downloads
 * - Unblocks author download restrictions (preventDownload / disableDownload / ACL / LongVideoControl)
 * - Redirects download URLs to max-quality clean streams (playAddr / playURL) and disables client watermarking
 * - Forces original unwatermarked URLs for photo carousels (AWEPhotoAlbumPhoto)
 * - Provides direct PHPhotoLibrary saving for current video or photo carousel
 */
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TTCMDownloadModule : NSObject

+ (void)install;

// Tracks the most recently displayed/playing AWEAwemeModel so the Settings menu can
// offer direct 1-tap watermark-free saving into iOS Photos at any time.
+ (void)setLastActiveAwemeModel:(nullable id)awemeModel;
+ (nullable id)lastActiveAwemeModel;

// Downloads the given AWEAwemeModel (video in highest H.264/HEVC quality or full photo carousel)
// directly into iOS Photos (PHPhotoLibrary) without watermarks.
+ (void)saveAwemeModelToPhotos:(id)awemeModel
                    completion:(nullable void (^)(BOOL success, NSString *message))completion;

@end

NS_ASSUME_NONNULL_END
